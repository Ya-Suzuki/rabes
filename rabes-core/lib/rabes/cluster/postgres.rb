# frozen_string_literal: true

require "pg"

module Rabes
  module Cluster
    # 担当の表を PostgreSQL に置くコーディネータ。期限は DB の時計で決めるので、
    # ノードの時計がずれていてもよい。
    class Postgres
      SCHEMA = <<~SQL
        CREATE TABLE IF NOT EXISTS rabes_nodes (
          id UUID PRIMARY KEY,
          address VARCHAR NOT NULL,
          expires_at TIMESTAMPTZ NOT NULL,
          leaving BOOLEAN NOT NULL DEFAULT FALSE
        );

        CREATE TABLE IF NOT EXISTS rabes_slots (
          slot INT PRIMARY KEY,
          node_id UUID
        );
      SQL

      # つながらないまま待ち続けて、期限を延ばせなくなるのを防ぐ
      TIMEOUTS = { connect_timeout: 3, tcp_user_timeout: 3000 }.freeze

      Connector = Data.define(:options) do
        def connect = Session.new(PG.connect(**options))
      end

      # @return [Connector] Ractorに渡せるコーディネータ
      def self.connector(**options)
        options = Rabes.configuration.postgres_options if options.empty?
        Ractor.make_shareable(Connector.new(options: TIMEOUTS.merge(options.transform_keys(&:to_sym))))
      end

      # 締め出しの記録（EventStore::Postgres::FENCE_SCHEMA）も一緒に作る
      def self.create_schema(**options)
        options = Rabes.configuration.postgres_options if options.empty?
        conn = PG.connect(**options)
        conn.exec(SCHEMA + EventStore::Postgres::FENCE_SCHEMA)
      ensure
        conn&.close
      end

      class Session
        def initialize(conn)
          @conn = conn
        end

        # 行はここで足す。スキーマだけを読み込んで作ったDB（Railsの schema.rb）には無いため
        def join(node_id, address, ttl)
          @conn.exec(<<~SQL)
            INSERT INTO rabes_slots (slot) SELECT generate_series(0, #{SLOTS - 1}) ON CONFLICT DO NOTHING
          SQL
          @conn.exec_params(<<~SQL, [node_id, address, ttl])
            INSERT INTO rabes_nodes (id, address, expires_at)
            VALUES ($1::uuid, $2, clock_timestamp() + $3::float8 * INTERVAL '1 second')
          SQL
        end

        def renew(node_id, ttl)
          @conn.exec_params(<<~SQL, [node_id, ttl]).cmd_tuples == 1
            UPDATE rabes_nodes SET expires_at = clock_timestamp() + $2::float8 * INTERVAL '1 second'
            WHERE id = $1::uuid
          SQL
        end

        # 行を消すのと延ばすのは同じ行ロックを取り合うので、延ばせたノードが消えることはない
        def dead_nodes
          @conn.exec("DELETE FROM rabes_nodes WHERE expires_at < clock_timestamp()")
          @conn.exec(<<~SQL).column_values(0)
            SELECT DISTINCT node_id FROM rabes_slots s
            WHERE node_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM rabes_nodes n WHERE n.id = s.node_id)
          SQL
        end

        def forget(node_id)
          @conn.exec_params("UPDATE rabes_slots SET node_id = NULL WHERE node_id = $1::uuid", [node_id])
        end

        def view
          owners = Array.new(SLOTS)
          @conn.exec("SELECT slot, node_id FROM rabes_slots").each { |row| owners[row["slot"].to_i] = row["node_id"] }
          nodes = @conn.exec("SELECT id, address, leaving FROM rabes_nodes").values
          [owners, nodes.to_h { |id, address, _| [id, address] }, nodes.filter_map { |id, _, leaving| id if leaving == "t" }]
        end

        def claim(node_id, limit)
          @conn.exec_params(<<~SQL, [node_id, limit]).column_values(0).map(&:to_i)
            UPDATE rabes_slots SET node_id = $1::uuid
            WHERE slot IN (SELECT slot FROM rabes_slots WHERE node_id IS NULL
                           ORDER BY slot LIMIT $2::int FOR UPDATE SKIP LOCKED)
            RETURNING slot
          SQL
        end

        # 渡した相手がもう居なくても、居なくなったノードの分として引き取られる（dead_nodes）
        def hand_over(node_id, slots, to)
          @conn.exec_params(<<~SQL, [node_id, "{#{slots.join(',')}}", to])
            UPDATE rabes_slots SET node_id = $3::uuid WHERE node_id = $1::uuid AND slot = ANY($2::int[])
          SQL
        end

        def retire(node_id)
          @conn.exec_params("UPDATE rabes_nodes SET leaving = TRUE WHERE id = $1::uuid", [node_id])
        end

        def leave(node_id)
          forget(node_id)
          @conn.exec_params("DELETE FROM rabes_nodes WHERE id = $1::uuid", [node_id])
        end

        def reconnect = @conn.reset

        def close
          @conn.close
        rescue PG::Error
          nil
        end
      end
    end
  end
end

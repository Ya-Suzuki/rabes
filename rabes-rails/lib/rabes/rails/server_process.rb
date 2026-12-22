# frozen_string_literal: true

module Rabes
  module Rails
    # Webサーバーのプロセスを、集約の担当としてクラスタに参加させる。
    #
    # サーバーがアプリを読み込む前に start することも、後に start することもある（Puma の
    # preload_app! の有無）。両方が揃ったときに参加する。Puma のプラグインから読まれるので、
    # このファイルは Rails も rabes 本体も require しない
    module ServerProcess
      RETRY_INTERVAL = 2

      @serving = false
      @app_ready = false

      class << self
        # このプロセスがリクエストを受ける。Puma のワーカーでは fork の後に呼ぶ
        def start
          @serving = true
          join if @app_ready
        end

        # Rails の設定が Rabes に反映された（Railtie から）
        def app_ready
          @app_ready = true
          join if @serving
        end

        # リクエストを処理し終えた後に呼ぶ。担当を他のプロセスに譲ってから戻る
        def stop
          return unless @serving

          @serving = false
          return unless @app_ready

          @joining&.join
          Rabes.leave_cluster
        end

        private

        # DBを待って起動が止まらないよう、裏で参加する。つながらなければ、つながるまで試す
        def join
          return unless Rabes.configuration.cluster

          @joining = Thread.new do
            Rabes.join_cluster
            ::Rails.logger&.info "[Rabes] joined the cluster"
          rescue StandardError => e
            ::Rails.logger&.error "[Rabes] #{e.message.strip}"
            sleep RETRY_INTERVAL
            retry if @serving
          end
        end
      end
    end
  end
end

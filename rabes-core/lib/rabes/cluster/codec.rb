# frozen_string_literal: true

require "json"

module Rabes
  module Cluster
    # ノード間で送る値とJSONの変換。
    #
    # Marshal は、受け取った側で任意のコードを動かせてしまうので使わない。型は保つので、
    # コマンドの中身は、同じノードで処理されても転送されても同じになる。
    # JSONに無い型は { "$" => 種類, "v" => 中身 } で表す。
    module Codec
      class Unsupported < Error; end

      CONSTANT = /\A[A-Z]\w*(::[A-Z]\w*)*\z/

      module_function

      def dump(value)
        case value
        when nil, true, false, Integer then value
        when Float then value.finite? ? value : tag("f", value.to_s)
        when String then dump_string(value)
        when Symbol then tag("s", value.name)
        when Array then value.map { |item| dump(item) }
        when Hash then tag("h", value.map { |key, item| [dump(key), dump(item)] })
        when Data then dump_data(value)
        when Time then tag("t", [value.to_i, value.nsec, value.utc? ? nil : value.utc_offset])
        else dump_library_type(value)
        end
      end

      def load(value)
        case value
        when Array then value.map { |item| load(item) }
        when Hash then load_tagged(value["$"], value["v"], value["c"])
        else value
        end
      end

      # name のクラスを返す。base のサブクラスでなければ Unsupported
      def constant(name, base)
        klass = Object.const_get(name) if name.is_a?(String) && CONSTANT.match?(name)
        return klass if klass.is_a?(Class) && klass < base

        raise Unsupported, "#{name.inspect} is not a #{base}"
      rescue NameError
        raise Unsupported, "#{name} is not defined on this node"
      end

      # 拒否の例外。インスタンス変数（理由など）も送る。送れないものを持つなら nil
      def dump_rejection(error)
        variables = error.instance_variables.to_h { |name| [name, error.instance_variable_get(name)] }
        [error.class.name, text(error.message), dump(variables)]
      rescue Unsupported
        nil
      end

      # initialize の引数は分からないので呼ばず、メッセージとインスタンス変数を戻す
      def load_rejection(class_name, message, variables)
        constant(class_name, Rejected).allocate.tap do |error|
          Exception.instance_method(:initialize).bind_call(error, message)
          load(variables).each { |name, value| error.instance_variable_set(name, value) }
        end
      end

      # 表示用の文字列。JSONにできないバイトは置き換える
      def text(string)
        string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
      end

      def tag(type, value) = { "$" => type, "v" => value }

      def dump_string(value)
        return value if value.encoding == Encoding::UTF_8 && value.valid_encoding?
        return value.encode(Encoding::UTF_8) if value.ascii_only?

        tag("b", [value.encoding.name, [value.b].pack("m0")])
      end

      def dump_data(value)
        raise Unsupported, "an anonymous Data class cannot be sent to another node" unless value.class.name

        { "$" => "d", "c" => value.class.name, "v" => value.to_h.transform_values { |item| dump(item) } }
      end

      def dump_library_type(value)
        case value.class.name
        when "Date" then tag("D", value.iso8601)
        when "BigDecimal" then tag("B", value.to_s)
        when "Rational" then tag("r", value.to_s)
        else raise Unsupported, "#{value.class} cannot be sent to another node"
        end
      end

      def load_tagged(type, value, class_name)
        case type
        when "s" then value.to_sym
        when "h" then value.to_h { |key, item| [load(key), load(item)] }
        when "d" then constant(class_name, Data).new(**value.to_h { |key, item| [key.to_sym, load(item)] })
        when "t" then load_time(*value)
        when "f" then { "NaN" => Float::NAN, "Infinity" => Float::INFINITY, "-Infinity" => -Float::INFINITY }.fetch(value)
        when "b" then value[1].unpack1("m0").force_encoding(value[0])
        when "D" then Date.iso8601(value)
        when "B" then BigDecimal(value)
        when "r" then Rational(value)
        else raise Unsupported, "unknown type #{type.inspect}"
        end
      end

      def load_time(seconds, nsec, offset)
        time = Time.at(seconds, nsec, :nsec)
        offset ? time.localtime(offset) : time.utc
      end
    end
  end
end

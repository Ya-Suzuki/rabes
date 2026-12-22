# frozen_string_literal: true

require "json"
require "openssl"
require "securerandom"
require "socket"

module Rabes
  module Cluster
    # ノード間のTCP接続。長さ（4バイト）+ JSON を送り合う。
    #
    # つないだ直後に、お互いが同じ秘密鍵を持っていることを確かめる（鍵そのものは送らない）。
    # 通信は暗号化しないので、信頼できるネットワークの中で使う。
    class Connection
      class Refused < Error; end

      MAX_FRAME = 16 * 1024 * 1024
      CONNECT_TIMEOUT = 1.0
      HANDSHAKE_TIMEOUT = 2.0

      def self.connect(address, secret)
        host, _, port = address.rpartition(":")
        socket = Socket.tcp(host, port.to_i, connect_timeout: CONNECT_TIMEOUT)
        new(socket).tap { |connection| connection.handshake(secret, :client) }
      rescue SystemCallError, SocketError, IOError => e
        socket&.close
        raise Refused, "could not connect to #{address}: #{e.message}"
      end

      def initialize(socket)
        @socket = socket
        @socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        @write_lock = Mutex.new
      end

      def handshake(secret, role)
        @socket.timeout = HANDSHAKE_TIMEOUT
        mine = SecureRandom.hex(32)
        write(mine)
        theirs = read
        peer = role == :client ? :server : :client
        raise Refused, "the peer is not a Rabes node" unless theirs.is_a?(String) && theirs.size == 64

        write(proof(secret, role, mine, theirs))
        answer = read
        unless answer.is_a?(String) && OpenSSL.secure_compare(answer, proof(secret, peer, theirs, mine))
          raise Refused, "the peer has a different cluster secret"
        end

        @socket.timeout = nil
      rescue Refused, IOError, SystemCallError, JSON::ParserError => e
        close
        raise e.is_a?(Refused) ? e : Refused.new("handshake failed: #{e.message}")
      end

      def write(message)
        body = JSON.generate(message)
        raise Codec::Unsupported, "message is too large (#{body.bytesize} bytes)" if body.bytesize > MAX_FRAME

        @write_lock.synchronize do
          written = false
          @socket.write([body.bytesize].pack("N") << body.b)
          written = true
        ensure
          # Timeout などで途中で止まったら、続きを送っても区切りがずれるので閉じる
          close unless written
        end
      end

      # 相手が閉じていたら nil
      def read
        header = @socket.read(4)
        return if header.nil? || header.bytesize < 4

        size = header.unpack1("N")
        raise IOError, "frame is too large" if size > MAX_FRAME

        body = @socket.read(size)
        JSON.parse(body.force_encoding(Encoding::UTF_8)) if body && body.bytesize == size
      end

      # もう送らない。相手が閉じるまで受け取れる
      def finish_writing
        @socket.close_write
      rescue IOError, SystemCallError
        nil
      end

      def close
        @socket.close
      rescue IOError
        nil
      end

      private

      # 役割を混ぜるので、相手の答えをそのまま送り返しても通らない
      def proof(secret, role, own, other)
        OpenSSL::HMAC.hexdigest("SHA256", secret, "rabes:#{role}:#{own}:#{other}")
      end
    end
  end
end

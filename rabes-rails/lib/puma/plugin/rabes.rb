# frozen_string_literal: true

require_relative "../../rabes/rails/server_process"

# config/puma.rb に plugin :rabes と書くと、Puma のプロセス（クラスタモードなら各ワーカー）が
# Rabes のクラスタに参加し、止まるときに担当を譲る。config.rabes に cluster が無ければ何もしない
Puma::Plugin.create do
  def start(launcher)
    server = Rabes::Rails::ServerProcess

    if launcher.options[:workers].to_i.positive?
      launcher.config.configure do |dsl|
        # Puma 7 で名前が変わった
        boot, shutdown = if dsl.respond_to?(:before_worker_boot)
                           %i[before_worker_boot before_worker_shutdown]
                         else
                           %i[on_worker_boot on_worker_shutdown]
                         end
        dsl.public_send(boot) { server.start }
        dsl.public_send(shutdown) { server.stop } # リクエストを処理し終えた後に呼ばれる
      end
    else
      server.start
      # シグナルハンドラの中で呼ばれることがあり、そこではロックを取れないので別スレッドで行う。
      # on_ で始まるほうは Puma 6 までの名前
      %i[after_stopped before_restart on_stopped on_restart].each do |event|
        launcher.events.register(event) { Thread.new { server.stop }.join }
      end
    end
  end
end

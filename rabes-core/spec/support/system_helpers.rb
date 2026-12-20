# frozen_string_literal: true

# ActorSystem を使うスペックの共通ヘルパー。使う側で system を定義する
module SystemHelpers
  def counter(id, klass = Counter) = klass.ref(id, system: system)

  # テスト用に集約のコピーを取り出して状態を見る
  def count(id, klass = Counter) = system.peek(klass, id).count

  def eventually(timeout: 3)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      raise "condition not met within #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end
end

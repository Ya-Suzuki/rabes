# frozen_string_literal: true

require_relative "../../lib/rabes"
require_relative "../../examples/bank_account"

RSpec.describe Rabes::Aggregate do
  # 集約そのもののテスト。過去のイベント（given）から集約を作り、コマンド（when）を渡して、
  # apply されたイベント（then）を確かめる。何も保存しないので、シャードもストアも要らない
  describe "in isolation" do
    def given(*events) = BankAccount.replay(events)

    it "applies events for a command without saving them" do
      account = given(BankAccount::MoneyDeposited[1000])

      account.handle(BankAccount::Withdraw[300])

      expect(account.pending_events).to eq([BankAccount::MoneyWithdrawn[300]])
      expect(account.balance).to eq(700)
    end

    it "rejects by raising the aggregate's own error" do
      account = given(BankAccount::MoneyDeposited[100])

      expect { account.handle(BankAccount::Withdraw[300]) }
        .to raise_error(BankAccount::InsufficientFunds, "balance is 100")
      expect(account.pending_events).to be_empty
    end

    it "does not count replayed events as pending" do
      expect(given(BankAccount::MoneyDeposited[1]).pending_events).to be_empty
    end

    it "refuses a command it has no handler for" do
      expect { given.handle(Data.define.new) }.to raise_error(Rabes::UnknownCommand)
    end

    it "lets initialize use the id" do
      klass = Class.new(described_class) do
        def self.name = "Named"
        attr_reader :label

        def initialize
          @label = "account #{id}"
        end
      end

      expect(klass.replay([], id: "42").label).to eq("account 42")
    end

    it "rejects a handler that uses local variables from outside the block" do
      outside = +"mutable"

      expect do
        Class.new(described_class) do
          def self.name = "Leaky"
          command(Struct) { outside }
        end
      end.to raise_error(ArgumentError, /cannot use local variables from outside the block/)
    end
  end

  describe "through a ref" do
    let(:event_store) { Rabes::EventStore::Memory.new }
    let(:account) { BankAccount.ref("test-account") }

    before do
      Rabes.configure { |c| c.event_store = event_store }
    end

    after { Rabes.shutdown }

    def balance = Rabes.system.peek(BankAccount, "test-account").balance

    it "persists the events and returns the new version" do
      expect(account.call(BankAccount::Deposit[500])).to eq(1)
      expect(event_store.read_stream("BankAccount-test-account")).to eq([BankAccount::MoneyDeposited[500]])
    end

    it "raises the rejection to the caller and saves nothing" do
      account.call(BankAccount::Deposit[1000])

      expect { account.call(BankAccount::Withdraw[2000]) }.to raise_error(BankAccount::InsufficientFunds)
      expect(event_store.stream_size("BankAccount-test-account")).to eq(1)
      expect(balance).to eq(1000)
    end

    it "restores the state from events" do
      account.call(BankAccount::Deposit[1000])
      account.call(BankAccount::Withdraw[300])
      Rabes.system.passivate(BankAccount, "test-account")

      expect(balance).to eq(700)
    end

    it "is only a reference" do
      expect(account).to eq(BankAccount.ref("test-account"))
      expect(account.stream_id).to eq("BankAccount-test-account")
      expect(account).not_to respond_to(:handle)
      expect(account.inspect).to eq('#<Rabes::Ref BankAccount "test-account">')
    end
  end
end

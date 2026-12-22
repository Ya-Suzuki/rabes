# frozen_string_literal: true

module Rabes
  # シャードや他のノードから届いた返信を、戻り値か例外にする
  module Reply
    module_function

    # 保存後のバージョンを返す
    def version(reply, stream_id)
      case reply
      in [:ok, version]
        version
      in [:rejected, error]
        raise error
      in [:rejected_as, error_class, message]
        raise Rejected, "#{error_class}: #{message}"
      in [:conflict, message]
        raise ConcurrencyError, message
      in [:crashed, error_class, message]
        raise ActorCrashed, "#{stream_id}: #{error_class}: #{message}"
      in [:disconnected, address]
        raise ShardUnavailable, "lost #{address} while waiting for the reply (the command may have been processed)"
      in [:shard_crashed]
        raise ShardUnavailable, "shard crashed while processing the request"
      in [:mailbox_full, _]
        raise MailboxFull, "#{stream_id}: mailbox is full"
      in [:undeliverable, message]
        raise Error, "#{stream_id}: the owner could not accept the command: #{message}"
      end
    end
  end
end

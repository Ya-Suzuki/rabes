---
title: Mailboxes and messaging
parent: How it works
nav_order: 2
---

# Mailboxes and messaging
{: .no_toc }

1. TOC
{:toc}

## One mailbox per actor

A shard first sorts incoming messages into the mailbox of the target actor. It then visits actors that have mail in turn, handling up to `throughput` messages (5 by default) for one actor before moving to the next, the same way Akka's dispatcher works.

With `throughput: 2`, sending six messages to `busy` and then one to `other` is processed in this order:

```
busy busy other busy busy busy busy
```

A backlog on one actor does not hold the others back for long: every other actor on the shard gets a turn every `throughput` messages. Messages for one actor are always processed in arrival order.

{: .note }
Actors switch only between messages. If a command handler blocks for a long time, every other actor on that shard waits too.

## Mailbox capacity

With `mailbox_capacity` set, an actor whose queue has reached that size accepts no more messages. Instead of using more and more memory when processing falls behind, senders are told the actor is overloaded.

| How it was sent | When the mailbox is full |
|---|---|
| `Ref#call` | `Rabes::MailboxFull` |
| `Ref#tell` | Dropped with a warning |

## Messaging between actors

Inside a command handler, send an asynchronous command to another aggregate through its ref.

```ruby
command Transfer do |cmd|
  raise InsufficientFunds if @balance < cmd.amount

  Account.ref(cmd.to).tell(Deposit[cmd.amount])
  apply MoneyTransferred[cmd.to, cmd.amount]
end
```

- Messages are sent after the command's events are persisted. Attempts that are refused, raise, or are retried after a conflict send nothing
- Delivery is at most once. If the process dies right after persisting, the message is lost; use event subscribers for anything that must arrive
- A command handler cannot wait for a reply (`Ref#call`): that would stall the shard, and deadlock if the other actor lives on the same shard

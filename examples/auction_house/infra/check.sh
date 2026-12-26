#!/usr/bin/env bash
# AWS 上で、入札を続けながらサーバーを全部入れ替えて、失敗しないかを確かめる（10分ほど）
set -euo pipefail

output() {
  aws cloudformation describe-stacks --stack-name AuctionHouse \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
cluster=$(output Cluster)
service=$(output Service)
log_group=$(output LogGroup)
service_info() {
  aws ecs describe-services --cluster "$cluster" --services "$service" --query "services[0].$1" --output "$2"
}

echo "入札するタスクを起動します..."
task=$(aws ecs run-task --cluster "$cluster" --launch-type FARGATE \
  --task-definition "$(service_info taskDefinition text)" \
  --network-configuration "$(service_info networkConfiguration json)" \
  --overrides '{"containerOverrides":[{"name":"web","command":["bin/rails","auction:steady_bids"],"environment":[{"name":"DURATION","value":"420"}]}]}' \
  --query 'tasks[0].taskArn' --output text)
aws ecs wait tasks-running --cluster "$cluster" --tasks "$task"
sleep 20 # 出品を作って入札を始めるまで

echo "サーバーを入れ替えます..."
aws ecs update-service --cluster "$cluster" --service "$service" --force-new-deployment >/dev/null
aws ecs wait services-stable --cluster "$cluster" --services "$service"

if [ "$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task" --query 'tasks[0].lastStatus' --output text)" = STOPPED ]; then
  echo "注意: 入れ替えが終わる前に入札が終わりました"
fi
echo "入れ替えが終わりました。入札が終わるのを待ちます..."
aws ecs wait tasks-stopped --cluster "$cluster" --tasks "$task"

aws logs get-log-events --log-group-name "$log_group" --log-stream-name "web/web/${task##*/}" \
  --start-from-head --query 'events[].message' --output text | tr '\t' '\n'

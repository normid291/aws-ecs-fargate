#!/usr/bin/env bash
# Deploys the two services behind an ALB. Images are built by GitHub Actions,
# not here: this account has no Docker and CodeBuild concurrency is zero.
# Safe to rerun, every step looks before it creates and updates if it exists.
set -euo pipefail

export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

cd "$(dirname "$0")"
PATH="$HOME/.local/bin:$PATH"
export PATH

REGION="${AWS_REGION:-eu-west-2}"
PROJECT="aws-ecs-fargate"
CLUSTER="$PROJECT"
ALB_NAME="$PROJECT-alb"
TG_BACKEND="$PROJECT-backend"
TG_FRONTEND="$PROJECT-frontend"
SG_ALB="$PROJECT-alb-sg"
SG_TASKS="$PROJECT-tasks-sg"
LOG_BACKEND="/ecs/$PROJECT/backend"
LOG_FRONTEND="/ecs/$PROJECT/frontend"
BACKEND_REPO="backend-api"
FRONTEND_REPO="frontend-web"
EXEC_ROLE="EcsTaskExecutionRole"
DESIRED=2
MIN=2
MAX=4
CPU=256
MEMORY=512

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; }

awsq() { aws "$@" --region "$REGION"; }

say "Checking prerequisites"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ok "account $ACCOUNT_ID, region $REGION"
for tool in aws gh git; do
  command -v "$tool" >/dev/null 2>&1 || { bad "$tool is required"; exit 1; }
done
if ! aws iam get-role --role-name "$EXEC_ROLE" >/dev/null 2>&1; then
  bad "role $EXEC_ROLE is missing"
  echo "     run ./iam/create-roles.sh first"
  exit 1
fi
if ! aws iam get-role --role-name "GitHubActionsEcrRole" >/dev/null 2>&1; then
  bad "role GitHubActionsEcrRole is missing"
  echo "     run ./iam/create-roles.sh first"
  exit 1
fi
ok "both IAM roles exist"

if [ -n "$(git status --porcelain)" ]; then
  bad "working tree is dirty, images would not match the commit"
  echo "     commit first: the image tag is the commit sha"
  exit 1
fi
TAG=$(git rev-parse HEAD)
SHORT=${TAG:0:7}
ok "commit $SHORT"

say "ECR repositories"
for repo in "$BACKEND_REPO" "$FRONTEND_REPO"; do
  if awsq ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1; then
    ok "$repo exists"
  else
    awsq ecr create-repository --repository-name "$repo" \
      --image-scanning-configuration scanOnPush=true \
      --encryption-configuration encryptionType=AES256 >/dev/null
    ok "$repo created, scan on push"
  fi
  # Without a lifecycle policy the repository grows with every push and
  # nobody notices until the storage line on the bill.
  awsq ecr put-lifecycle-policy --repository-name "$repo" \
    --lifecycle-policy-text '{
      "rules": [{
        "rulePriority": 1,
        "description": "Keep the ten most recent images",
        "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 10},
        "action": {"type": "expire"}
      }]
    }' >/dev/null
done
awsq ecr put-image-scanning-configuration --repository-name "$BACKEND_REPO" --image-scanning-configuration scanOnPush=true >/dev/null 2>&1 || true
awsq ecr put-image-scanning-configuration --repository-name "$FRONTEND_REPO" --image-scanning-configuration scanOnPush=true >/dev/null 2>&1 || true

say "Images for $SHORT"
image_exists() {
  awsq ecr describe-images --repository-name "$1" --image-ids imageTag="$TAG" >/dev/null 2>&1
}
if image_exists "$BACKEND_REPO" && image_exists "$FRONTEND_REPO"; then
  ok "both images already in ECR"
else
  warn "images are built by GitHub Actions, not here"
  TIP_SHA=$(git rev-parse origin/main 2>/dev/null || echo "")
  if [ "$TAG" != "$TIP_SHA" ]; then
    bad "this commit is not the tip of origin/main, cannot dispatch a build for it"
    echo "     push it first: git push origin main"
    exit 1
  fi
  gh workflow run build-and-push.yml --ref main >/dev/null
  ok "build dispatched, waiting"
  RUN_ID=""
  for _ in $(seq 1 30); do
    sleep 5
    RUN_ID=$(gh run list --workflow build-and-push.yml --limit 1 \
      --json databaseId,headSha,status --jq ".[] | select(.headSha==\"$TAG\") | .databaseId" 2>/dev/null | head -1)
    [ -n "$RUN_ID" ] && break
  done
  if [ -z "$RUN_ID" ]; then
    bad "no run appeared for $SHORT"
    exit 1
  fi
  gh run watch "$RUN_ID" --exit-status >/dev/null 2>&1 || {
    bad "build run $RUN_ID failed"
    echo "     gh run view $RUN_ID --log-failed"
    exit 1
  }
  ok "build run $RUN_ID succeeded"
  # A skipped build is green: the job is gated on the account variable. Read
  # ECR back instead of trusting the run's colour.
  for repo in "$BACKEND_REPO" "$FRONTEND_REPO"; do
    if ! image_exists "$repo"; then
      bad "$repo has no image for $SHORT after the build"
      echo "     check the run: gh run view $RUN_ID"
      echo "     and the role trust: ./iam/create-roles.sh"
      exit 1
    fi
  done
  ok "both images are in ECR tagged ${SHORT}"
fi

BACKEND_IMAGE="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${BACKEND_REPO}:${TAG}"
FRONTEND_IMAGE="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${FRONTEND_REPO}:${TAG}"

say "Log groups"
for lg in "$LOG_BACKEND" "$LOG_FRONTEND"; do
  if awsq logs describe-log-groups --log-group-name-prefix "$lg" \
      --query "logGroups[?logGroupName=='$lg'].logGroupName" --output text | grep -q .; then
    ok "$lg exists"
  else
    awsq logs create-log-group --log-group-name "$lg" >/dev/null
    ok "$lg created"
  fi
  awsq logs put-retention-policy --log-group-name "$lg" --retention-in-days 7 >/dev/null
done
ok "retention 7 days on both"

say "Cluster"
if awsq ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null | grep -q ACTIVE; then
  ok "$CLUSTER is active"
else
  awsq ecs create-cluster --cluster-name "$CLUSTER" \
    --capacity-providers FARGATE --settings name=containerInsights,value=enabled >/dev/null
  ok "$CLUSTER created"
fi
# Container Insights is checked but not forced. The account-level setting is
# disabled for this user and that wins: update-cluster-settings succeeds and
# the cluster still reports no settings, which is why this does not retry.
INSIGHTS=$(awsq ecs describe-clusters --clusters "$CLUSTER" \
  --query 'clusters[0].settings[?name==`containerInsights`].value' --output text)
if [ "$INSIGHTS" = "enabled" ]; then
  ok "container insights enabled"
else
  ACCOUNT_INSIGHTS=$(awsq ecs list-account-settings --effective-settings \
    --query 'settings[?name==`containerInsights`].value' --output text)
  warn "container insights off: the account setting is '${ACCOUNT_INSIGHTS:-unknown}' and overrides the cluster"
fi

say "Network"
VPC_ID=$(awsq ec2 describe-vpcs --filters "Name=isDefault,Values=true" --query 'Vpcs[0].VpcId' --output text)
if [ "$VPC_ID" = "None" ] || [ -z "$VPC_ID" ]; then
  bad "no default VPC, this project expects one"
  exit 1
fi
ok "default VPC $VPC_ID"
# Two subnets in different AZs, sorted so a rerun picks the same pair.
SUBNETS=$(awsq ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'sort_by(Subnets,&AvailabilityZone)[].SubnetId' --output text | tr '\t' '\n' | head -2 | paste -sd, -)
SUBNET_LIST=${SUBNETS//,/ }
if [ "$(echo "$SUBNET_LIST" | wc -w)" -lt 2 ]; then
  bad "need subnets in at least two AZs"
  exit 1
fi
ok "subnets $SUBNETS"

get_sg() { awsq ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$1" --query 'SecurityGroups[0].GroupId' --output text; }
ALB_SG_ID=$(get_sg "$SG_ALB")
if [ "$ALB_SG_ID" = "None" ]; then
  ALB_SG_ID=$(awsq ec2 create-security-group --group-name "$SG_ALB" \
    --description "HTTP from the internet to the ALB only" --vpc-id "$VPC_ID" --query GroupId --output text)
  awsq ec2 create-tags --resources "$ALB_SG_ID" --tags Key=Project,Value=$PROJECT Key=ManagedBy,Value=opencode >/dev/null
  awsq ec2 authorize-security-group-ingress --group-id "$ALB_SG_ID" \
    --protocol tcp --port 80 --cidr 0.0.0.0/0 >/dev/null
  ok "ALB group created, 80 from anywhere"
else
  ok "ALB group exists"
fi
TASKS_SG_ID=$(get_sg "$SG_TASKS")
if [ "$TASKS_SG_ID" = "None" ]; then
  TASKS_SG_ID=$(awsq ec2 create-security-group --group-name "$SG_TASKS" \
    --description "Container ports from the ALB group only, no egress restrictions beyond that" \
    --vpc-id "$VPC_ID" --query GroupId --output text)
  awsq ec2 create-tags --resources "$TASKS_SG_ID" --tags Key=Project,Value=$PROJECT Key=ManagedBy,Value=opencode >/dev/null
  awsq ec2 authorize-security-group-ingress --group-id "$TASKS_SG_ID" \
    --protocol tcp --port 3000 --source-group "$ALB_SG_ID" >/dev/null
  awsq ec2 authorize-security-group-ingress --group-id "$TASKS_SG_ID" \
    --protocol tcp --port 8080 --source-group "$ALB_SG_ID" >/dev/null
  ok "task group created, 3000 and 8080 from the ALB group"
else
  ok "task group exists"
fi

say "Load balancer"
ALB_ARN=$(awsq elbv2 describe-load-balancers --names "$ALB_NAME" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
if [ -z "$ALB_ARN" ] || [ "$ALB_ARN" = "None" ]; then
  ALB_ARN=$(awsq elbv2 create-load-balancer --name "$ALB_NAME" \
    --subnets $SUBNET_LIST --security-groups "$ALB_SG_ID" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  ok "created $ALB_NAME"
else
  ok "$ALB_NAME exists"
fi
awsq elbv2 add-tags --resource-arns "$ALB_ARN" --tags Key=Project,Value=$PROJECT Key=ManagedBy,Value=opencode >/dev/null 2>&1 || true

ALB_DNS=$(awsq elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)
ok "dns $ALB_DNS"

ensure_tg() { # name port path
  # Everything except the ARN goes to stderr: the caller captures stdout, so a
  # progress line here would be glued onto the ARN.
  local tg
  tg=$(awsq elbv2 describe-target-groups --names "$1" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)
  if [ -z "$tg" ] || [ "$tg" = "None" ]; then
    tg=$(awsq elbv2 create-target-group --name "$1" --protocol HTTP --port "$2" \
      --vpc-id "$VPC_ID" --target-type ip --health-check-path "$3" \
      --health-check-interval-seconds 15 --health-check-timeout-seconds 5 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
      --matcher HttpCode=200 --query 'TargetGroups[0].TargetGroupArn' --output text)
    awsq elbv2 add-tags --resource-arns "$tg" --tags Key=Project,Value=$PROJECT Key=ManagedBy,Value=opencode >/dev/null 2>&1 || true
    ok "target group $1, port $2, check $3" >&2
  else
    ok "target group $1 exists" >&2
  fi
  printf '%s' "$tg"
}
TG_BACKEND_ARN=$(ensure_tg "$TG_BACKEND" 3000 /health)
TG_FRONTEND_ARN=$(ensure_tg "$TG_FRONTEND" 8080 /)

LISTENER_ARN=$(awsq elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`80`].ListenerArn' --output text 2>/dev/null || true)
if [ -z "$LISTENER_ARN" ] || [ "$LISTENER_ARN" = "None" ]; then
  LISTENER_ARN=$(awsq elbv2 create-listener --load-balancer-arn "$ALB_ARN" \
    --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=$TG_FRONTEND_ARN" \
    --query 'Listeners[0].ListenerArn' --output text)
  ok "listener 80, default to the frontend"
else
  ok "listener 80 exists"
fi

if awsq elbv2 describe-rules --listener-arn "$LISTENER_ARN" \
    --query "Rules[?Conditions[0].Values[0]=='/api/*'].Priority" --output text | grep -qE '^[0-9]+$'; then
  ok "/api/* rule exists"
else
  awsq elbv2 create-rule --listener-arn "$LISTENER_ARN" --priority 10 \
    --conditions Field=path-pattern,Values='/api/*' \
    --actions "Type=forward,TargetGroupArn=$TG_BACKEND_ARN" >/dev/null
  ok "/api/* forwarded to the backend"
fi

say "Task definitions"
register_task() { # family image container port loggroup extra-env-json
  local family=$1 image=$2 container=$3 port=$4 log=$5 extra=$6
  local json
  json=$(cat <<JSON
{
  "family": "$family",
  "networkMode": "awsvpc",
  "requiresCompatibilities": ["FARGATE"],
  "cpu": "$CPU",
  "memory": "$MEMORY",
  "executionRoleArn": "arn:aws:iam::${ACCOUNT_ID}:role/${EXEC_ROLE}",
  "runtimePlatform": { "cpuArchitecture": "X86_64", "operatingSystemFamily": "LINUX" },
  "containerDefinitions": [{
    "name": "$container",
    "image": "$image",
    "essential": true,
    "portMappings": [{ "containerPort": $port, "protocol": "tcp" }],
    "environment": [
      { "name": "PORT", "value": "$port" },
      { "name": "AWS_REGION", "value": "$REGION" }
      ${extra}
    ],
    "linuxParameters": { "initProcessEnabled": true },
    "logConfiguration": {
      "logDriver": "awslogs",
      "options": {
        "awslogs-group": "$log",
        "awslogs-region": "$REGION",
        "awslogs-stream-prefix": "ecs"
      }
    }
  }]
}
JSON
)
  printf '%s' "$json" > "/tmp/opencode/${family}.json"
  awsq ecs register-task-definition --cli-input-json "file:///tmp/opencode/${family}.json" \
    --query 'taskDefinition.revision' --output text
}

BACKEND_REV=$(register_task "$PROJECT-backend" "$BACKEND_IMAGE" backend 3000 "$LOG_BACKEND" \
  ', { "name": "COMMIT_SHA", "value": "'"$TAG"'" }')
ok "backend revision $BACKEND_REV"
FRONTEND_REV=$(register_task "$PROJECT-frontend" "$FRONTEND_IMAGE" frontend 8080 "$LOG_FRONTEND" '')
ok "frontend revision $FRONTEND_REV"

say "Services"
ensure_service() { # name taskdef container port tg
  local name=$1 taskdef=$2 container=$3 port=$4 tg=$5
  local exists
  exists=$(awsq ecs describe-services --cluster "$CLUSTER" --services "$name" \
    --query "services[?serviceName=='$name'].status" --output text 2>/dev/null | head -1)
  if [ "$exists" = "ACTIVE" ]; then
    awsq ecs update-service --cluster "$CLUSTER" --service "$name" \
      --task-definition "$taskdef" --force-new-deployment >/dev/null
    ok "$name updated to $taskdef"
  else
    awsq ecs create-service --cluster "$CLUSTER" --service-name "$name" \
      --task-definition "$taskdef" --desired-count "$DESIRED" --launch-type FARGATE \
      --platform-version LATEST \
      --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$TASKS_SG_ID],assignPublicIp=ENABLED}" \
      --load-balancers "targetGroupArn=$tg,containerName=$container,containerPort=$port" \
      --health-check-grace-period-seconds 60 \
      --deployment-configuration "deploymentCircuitBreaker={enable=true,rollback=true},maximumPercent=200,minimumHealthyPercent=100" \
      --tags key=Project,value=$PROJECT key=ManagedBy,value=opencode >/dev/null
    ok "$name created, $DESIRED tasks"
  fi
}
ensure_service "$PROJECT-backend" "$PROJECT-backend:$BACKEND_REV" backend 3000 "$TG_BACKEND_ARN"
ensure_service "$PROJECT-frontend" "$PROJECT-frontend:$FRONTEND_REV" frontend 8080 "$TG_FRONTEND_ARN"

say "Autoscaling"
for svc in "$PROJECT-backend" "$PROJECT-frontend"; do
  awsq application-autoscaling register-scalable-target \
    --service-namespace ecs \
    --resource-id "service/$CLUSTER/$svc" \
    --scalable-dimension ecs:service:DesiredCount \
    --min-capacity "$MIN" --max-capacity "$MAX" >/dev/null 2>&1 || true
  awsq application-autoscaling put-scaling-policy \
    --service-namespace ecs \
    --resource-id "service/$CLUSTER/$svc" \
    --scalable-dimension ecs:service:DesiredCount \
    --policy-name "$svc-cpu" \
    --policy-type TargetTrackingScaling \
    --target-tracking-scaling-policy-configuration '{
      "TargetValue": 70.0,
      "PredefinedMetricSpecification": {"PredefinedMetricType": "ECSServiceAverageCPUUtilization"},
      "ScaleInCooldown": 300,
      "ScaleOutCooldown": 60
    }' >/dev/null
done
ok "cpu target 70, $MIN to $MAX tasks per service"

say "Waiting for the services to stabilise"
warn "this usually takes three to five minutes"
if timeout 900 aws ecs wait services-stable --cluster "$CLUSTER" \
    --services "$PROJECT-backend" "$PROJECT-frontend" --region "$REGION"; then
  ok "both services stable"
else
  bad "services did not stabilise within 15 minutes"
  awsq ecs describe-services --cluster "$CLUSTER" --services "$PROJECT-backend" "$PROJECT-frontend" \
    --query 'services[].[serviceName,runningCount,desiredCount,deployments[0].rolloutState]' --output table
  exit 1
fi

say "Smoke test"
ATTEMPT=0
while [ "$ATTEMPT" -lt 20 ]; do
  CODE=$(curl -sS -m 5 -o /tmp/opencode/p7-home.html -w '%{http_code}' "http://$ALB_DNS/" 2>/dev/null || true)
  [ "$CODE" = "200" ] && break
  sleep 5
  ATTEMPT=$((ATTEMPT + 1))
done
if [ "$CODE" = "200" ] && grep -q "ECS Fargate, two services" /tmp/opencode/p7-home.html; then
  ok "GET / served by the frontend"
else
  bad "GET / returned $CODE"
fi

API=$(curl -sS -m 5 "http://$ALB_DNS/api/data" 2>/dev/null || true)
if printf '%s' "$API" | grep -q '"service":"backend"'; then
  ok "/api/data answered by the backend"
  printf '%s' "$API" | python3 -m json.tool 2>/dev/null | sed 's/^/        /' || true
else
  bad "/api/data did not answer: ${API:-no response}"
fi

cat > deployment-info.txt <<EOF
account=$ACCOUNT_ID
region=$REGION
commit=$TAG
alb_dns=$ALB_DNS
url=http://$ALB_DNS/
cluster=$CLUSTER
subnets=$SUBNETS
alb_sg=$ALB_SG_ID
tasks_sg=$TASKS_SG_ID
EOF

echo
echo "URL: http://$ALB_DNS/"
echo "Run ./verify.sh to read it all back from AWS."

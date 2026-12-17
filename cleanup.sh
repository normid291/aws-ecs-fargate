#!/usr/bin/env bash
# Removes the cluster, services, load balancer, target groups, security groups,
# repositories and log groups, then reads the account back. The IAM roles are
# left alone: they are reusable and this script does not delete IAM.
#
# Order matters. The load balancer must go before its target groups, and the
# security groups cannot go until the ALB and every task network interface are
# released, which is why that step retries.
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
BACKEND_REPO="backend-api"
FRONTEND_REPO="frontend-web"

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; }

awsq() { aws "$@" --region "$REGION"; }

ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y) ASSUME_YES=1 ;;
    *) echo "unknown option: $arg"; exit 2 ;;
  esac
done

if ! command -v aws >/dev/null 2>&1; then
  bad "aws CLI is required"
  exit 1
fi

if [ "$ASSUME_YES" != "1" ]; then
  echo "This deletes the ECS cluster, both services, the load balancer, target"
  echo "groups, security groups, both ECR repositories with their images, and"
  echo "both log groups for $PROJECT in $REGION."
  read -r -p "Type $PROJECT to continue: " ANSWER
  [ "$ANSWER" = "$PROJECT" ] || { echo "aborted"; exit 1; }
fi

say "ECS"
for svc in "$PROJECT-backend" "$PROJECT-frontend"; do
  STATUS=$(awsq ecs describe-services --cluster "$CLUSTER" --services "$svc" \
    --query 'services[?status==`ACTIVE`].status' --output text 2>/dev/null | head -1 || true)
  if [ "$STATUS" = "ACTIVE" ]; then
    awsq ecs update-service --cluster "$CLUSTER" --service "$svc" --desired-count 0 >/dev/null
    ok "$svc scaled to 0"
  else
    ok "$svc not running"
  fi
done
for svc in "$PROJECT-backend" "$PROJECT-frontend"; do
  awsq ecs delete-service --cluster "$CLUSTER" --service "$svc" --force >/dev/null 2>&1 || true
done
ok "services deleted"

# Tasks take a moment to release their network interfaces.
for _ in $(seq 1 30); do
  RUNNING=$(awsq ecs list-tasks --cluster "$CLUSTER" --desired-status RUNNING --query 'length(taskArns)' --output text 2>/dev/null || echo 0)
  [ "$RUNNING" = "0" ] && break
  sleep 10
done
ok "no tasks left"

if awsq ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null | grep -q ACTIVE; then
  awsq ecs delete-cluster --cluster "$CLUSTER" >/dev/null
  ok "cluster deleted"
else
  ok "cluster already gone"
fi

say "Load balancer"
ALB_ARN=$(awsq elbv2 describe-load-balancers --names "$ALB_NAME" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
if [ -n "$ALB_ARN" ] && [ "$ALB_ARN" != "None" ]; then
  awsq elbv2 delete-load-balancer --load-balancer-arn "$ALB_ARN" >/dev/null
  ok "delete requested"
  for _ in $(seq 1 30); do
    if ! awsq elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" >/dev/null 2>&1; then break; fi
    sleep 5
  done
  ok "load balancer gone"
else
  ok "already gone"
fi

say "Target groups"
for tg in "$TG_BACKEND" "$TG_FRONTEND"; do
  ARN=$(awsq elbv2 describe-target-groups --names "$tg" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)
  if [ -n "$ARN" ] && [ "$ARN" != "None" ]; then
    awsq elbv2 delete-target-group --target-group-arn "$ARN" >/dev/null
    ok "$tg deleted"
  else
    ok "$tg already gone"
  fi
done

say "Security groups"
VPC_ID=$(awsq ec2 describe-vpcs --filters "Name=isDefault,Values=true" --query 'Vpcs[0].VpcId' --output text)
for sg in "$SG_TASKS" "$SG_ALB"; do
  SG_ID=$(awsq ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$sg" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
  if [ -z "$SG_ID" ] || [ "$SG_ID" = "None" ]; then
    ok "$sg already gone"
    continue
  fi
  for attempt in 1 2 3 4 5 6; do
    if awsq ec2 delete-security-group --group-id "$SG_ID" >/dev/null 2>&1; then
      ok "$sg deleted"
      break
    fi
    if [ "$attempt" = "6" ]; then
      bad "$sg still in use, an interface is holding it"
    else
      sleep 10
    fi
  done
done

say "Images, logs and repositories"
for repo in "$BACKEND_REPO" "$FRONTEND_REPO"; do
  if awsq ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1; then
    awsq ecr delete-repository --repository-name "$repo" --force >/dev/null
    ok "$repo and its images deleted"
  else
    ok "$repo already gone"
  fi
done
for lg in "/ecs/$PROJECT/backend" "/ecs/$PROJECT/frontend"; do
  awsq logs delete-log-group --log-group-name "$lg" >/dev/null 2>&1 && ok "$lg deleted" || ok "$lg already gone"
done

# Container Insights writes its own log group outside /ecs, so the two names
# above miss it. It is created by the cluster the first time insights run,
# which makes it easy to leave behind and it keeps billing for storage.
while read -r lg; do
  [ -n "$lg" ] || continue
  if awsq logs delete-log-group --log-group-name "$lg" >/dev/null 2>&1; then
    ok "$lg deleted"
  else
    bad "$lg could not be deleted"
  fi
done < <(awsq logs describe-log-groups \
  --log-group-name-prefix "/aws/ecs/containerinsights/$PROJECT/" \
  --query 'logGroups[].logGroupName' --output text | tr '\t' '\n')

say "Reading the account back"
LEFT=0
if awsq ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null | grep -q ACTIVE; then
  bad "cluster still active"; LEFT=1
elif awsq ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null | grep -q INACTIVE; then
  # A deleted cluster stays visible as INACTIVE for a while. It runs nothing
  # and bills nothing; saying so is better than pretending it is gone.
  ok "cluster is INACTIVE, ECS keeps the record briefly"
else ok "no cluster"; fi
if awsq elbv2 describe-load-balancers --names "$ALB_NAME" >/dev/null 2>&1; then
  bad "load balancer still exists"; LEFT=1
else ok "no load balancer"; fi
for tg in "$TG_BACKEND" "$TG_FRONTEND"; do
  if awsq elbv2 describe-target-groups --names "$tg" >/dev/null 2>&1; then bad "$tg still exists"; LEFT=1; else ok "$tg gone"; fi
done
for sg in "$SG_ALB" "$SG_TASKS"; do
  if awsq ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$sg" --query 'length(SecurityGroups)' --output text | grep -qv '^0$'; then
    bad "$sg still exists"; LEFT=1
  else ok "$sg gone"; fi
done
for repo in "$BACKEND_REPO" "$FRONTEND_REPO"; do
  if awsq ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1; then bad "$repo still exists"; LEFT=1; else ok "$repo gone"; fi
done
for lg in "/ecs/$PROJECT/backend" "/ecs/$PROJECT/frontend"; do
  if awsq logs describe-log-groups --log-group-name-prefix "$lg" --query 'length(logGroups)' --output text | grep -qv '^0$'; then
    bad "$lg still exists"; LEFT=1
  else ok "$lg gone"; fi
done
if awsq logs describe-log-groups --log-group-name-prefix "/aws/ecs/containerinsights/$PROJECT/" \
    --query 'length(logGroups)' --output text | grep -qv '^0$'; then
  bad "the container insights log group still exists"; LEFT=1
else ok "no container insights log group"; fi

warn "IAM roles GitHubActionsEcrRole and EcsTaskExecutionRole were left on purpose"
echo "     aws iam delete-role-policy --role-name GitHubActionsEcrRole --policy-name GitHubActionsEcrPush"
echo "     aws iam delete-role --role-name GitHubActionsEcrRole"
echo "     aws iam detach-role-policy --role-name EcsTaskExecutionRole --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
echo "     aws iam delete-role --role-name EcsTaskExecutionRole"

echo
if [ "$LEFT" = "0" ]; then
  echo -e "${GREEN}Teardown complete, nothing from this project remains${NC}"
else
  echo -e "${RED}Something survived, see the FAIL lines above${NC}"
  exit 1
fi

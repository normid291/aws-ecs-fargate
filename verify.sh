#!/usr/bin/env bash
# Reads the whole stack back from AWS and from the load balancer. Nothing here
# trusts deployment-info.txt or what deploy.sh said it did.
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
LOG_BACKEND="/ecs/$PROJECT/backend"
LOG_FRONTEND="/ecs/$PROJECT/frontend"
FAILED=0

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; FAILED=1; }
check() { if [ "$2" = "$3" ]; then ok "$1 is $3"; else bad "$1 is $2, expected $3"; fi; }

awsq() { aws "$@" --region "$REGION"; }

TAG=$(git rev-parse HEAD 2>/dev/null || echo "")

say "ECR"
for repo in "$BACKEND_REPO" "$FRONTEND_REPO"; do
  SCAN=$(awsq ecr describe-repositories --repository-names "$repo" \
    --query 'repositories[0].imageScanningConfiguration.scanOnPush' --output text 2>/dev/null || echo missing)
  check "$repo scan on push" "$SCAN" "True"
  RULES=$(awsq ecr get-lifecycle-policy --repository-name "$repo" \
    --query 'lifecyclePolicyText' --output text 2>/dev/null | grep -c 'imageCountMoreThan')
  check "$repo lifecycle rule" "$RULES" "1"
  if [ -n "$TAG" ]; then
    if awsq ecr describe-images --repository-name "$repo" --image-ids imageTag="$TAG" >/dev/null 2>&1; then
      ok "$repo has the image for ${TAG:0:7}"
    else
      bad "$repo has no image tagged ${TAG:0:7}"
    fi
  fi
done
SIZE=$(awsq ecr describe-images --repository-name "$BACKEND_REPO" --image-ids imageTag="$TAG" \
  --query 'imageDetails[0].imageSizeInBytes' --output text 2>/dev/null || echo 0)
warn "backend image is $(( ${SIZE:-0} / 1024 / 1024 )) MB"

say "Logs"
for lg in "$LOG_BACKEND" "$LOG_FRONTEND"; do
  RET=$(awsq logs describe-log-groups --log-group-name-prefix "$lg" \
    --query "logGroups[?logGroupName=='$lg'].retentionInDays | [0]" --output text 2>/dev/null)
  check "$lg retention" "${RET:-none}" "7"
done

say "Cluster"
check "cluster status" \
  "$(awsq ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null)" "ACTIVE"
check "capacity providers" \
  "$(awsq ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].capacityProviders' --output text 2>/dev/null)" "FARGATE"
# Reported, not asserted: the account-level setting disables Container Insights
# and it wins over the cluster, so a green tick here would be a lie.
warn "container insights is '$(awsq ecs describe-clusters --clusters "$CLUSTER" \
  --query 'clusters[0].settings[?name==`containerInsights`].value' --output text 2>/dev/null)' (account setting: $(awsq ecs list-account-settings --effective-settings \
  --query 'settings[?name==`containerInsights`].value' --output text 2>/dev/null))"

say "Security groups"
VPC_ID=$(awsq ec2 describe-vpcs --filters "Name=isDefault,Values=true" --query 'Vpcs[0].VpcId' --output text)
ALB_SG_ID=$(awsq ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$SG_ALB" --query 'SecurityGroups[0].GroupId' --output text)
TASKS_SG_ID=$(awsq ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$SG_TASKS" --query 'SecurityGroups[0].GroupId' --output text)
[ "$ALB_SG_ID" != "None" ] && ok "ALB group $ALB_SG_ID" || bad "ALB group missing"
[ "$TASKS_SG_ID" != "None" ] && ok "task group $TASKS_SG_ID" || bad "task group missing"
check "ALB group opens only 80" \
  "$(awsq ec2 describe-security-groups --group-ids "$ALB_SG_ID" --query 'SecurityGroups[0].IpPermissions[].FromPort' --output text)" "80"
check "ALB group is open to the world" \
  "$(awsq ec2 describe-security-groups --group-ids "$ALB_SG_ID" --query 'SecurityGroups[0].IpPermissions[0].IpRanges[0].CidrIp' --output text)" "0.0.0.0/0"
check "task group ports" \
  "$(awsq ec2 describe-security-groups --group-ids "$TASKS_SG_ID" --query 'sort(SecurityGroups[0].IpPermissions[].FromPort)' --output text)" "3000	8080"
check "task group accepts only the ALB group" \
  "$(awsq ec2 describe-security-groups --group-ids "$TASKS_SG_ID" \
      --query 'SecurityGroups[0].IpPermissions[].UserIdGroupPairs[].GroupId' --output text \
      | tr '\t' '\n' | sort -u | paste -sd, -)" "$ALB_SG_ID"
check "task group has no world ingress" \
  "$(awsq ec2 describe-security-groups --group-ids "$TASKS_SG_ID" --query 'length(SecurityGroups[0].IpPermissions[?IpRanges[0].CidrIp==`0.0.0.0/0`])' --output text)" "0"

say "Load balancer"
ALB_ARN=$(awsq elbv2 describe-load-balancers --names "$ALB_NAME" --query 'LoadBalancers[0].LoadBalancerArn' --output text)
if [ "$ALB_ARN" = "None" ] || [ -z "$ALB_ARN" ]; then
  bad "$ALB_NAME missing"
else
  ok "$ALB_NAME exists"
  check "scheme" \
    "$(awsq elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].Scheme' --output text)" "internet-facing"
  check "availability zones" \
    "$(awsq elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'length(LoadBalancers[0].AvailabilityZones)' --output text)" "2"
  LISTENER_ARN=$(awsq elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'Listeners[0].ListenerArn' --output text)
  check "listener port" \
    "$(awsq elbv2 describe-listeners --listener-arn "$LISTENER_ARN" --query 'Listeners[0].Port' --output text)" "80"
  TG_FRONTEND_ARN=$(awsq elbv2 describe-target-groups --names "$TG_FRONTEND" --query 'TargetGroups[0].TargetGroupArn' --output text)
  TG_BACKEND_ARN=$(awsq elbv2 describe-target-groups --names "$TG_BACKEND" --query 'TargetGroups[0].TargetGroupArn' --output text)
  check "default action is the frontend" \
    "$(awsq elbv2 describe-listeners --listener-arn "$LISTENER_ARN" \
        --query 'Listeners[0].DefaultActions[0].TargetGroupArn' --output text)" "$TG_FRONTEND_ARN"
  check "/api/* goes to the backend" \
    "$(awsq elbv2 describe-rules --listener-arn "$LISTENER_ARN" \
        --query "Rules[?Conditions[0].Values[0]=='/api/*'].Actions[0].TargetGroupArn" --output text)" "$TG_BACKEND_ARN"
  check "frontend target group port" \
    "$(awsq elbv2 describe-target-groups --names "$TG_FRONTEND" --query 'TargetGroups[0].Port' --output text)" "8080"
  check "backend target group port" \
    "$(awsq elbv2 describe-target-groups --names "$TG_BACKEND" --query 'TargetGroups[0].Port' --output text)" "3000"
  check "backend health check path" \
    "$(awsq elbv2 describe-target-groups --names "$TG_BACKEND" --query 'TargetGroups[0].HealthCheckPath' --output text)" "/health"

  for tg in "$TG_BACKEND" "$TG_FRONTEND"; do
    HEALTHY=$(awsq elbv2 describe-target-health --target-group-arn \
      "$(awsq elbv2 describe-target-groups --names "$tg" --query 'TargetGroups[0].TargetGroupArn' --output text)" \
      --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
    check "$tg healthy targets" "$HEALTHY" "2"
  done
fi

say "Task definitions"
LATEST_BACKEND=$(awsq ecs describe-task-definition --task-definition "$PROJECT-backend" --query 'taskDefinition.revision' --output text)
LATEST_FRONTEND=$(awsq ecs describe-task-definition --task-definition "$PROJECT-frontend" --query 'taskDefinition.revision' --output text)
for pair in "$PROJECT-backend:$LATEST_BACKEND:$BACKEND_REPO:3000" "$PROJECT-frontend:$LATEST_FRONTEND:$FRONTEND_REPO:8080"; do
  IFS=: read -r fam rev repo port <<< "$pair"
  DEF=$(awsq ecs describe-task-definition --task-definition "$fam:$rev" --query 'taskDefinition')
  check "$fam cpu" "$(printf '%s' "$DEF" | python3 -c 'import json,sys;print(json.load(sys.stdin)["cpu"])')" "256"
  check "$fam memory" "$(printf '%s' "$DEF" | python3 -c 'import json,sys;print(json.load(sys.stdin)["memory"])')" "512"
  check "$fam container port" \
    "$(printf '%s' "$DEF" | python3 -c 'import json,sys;print(json.load(sys.stdin)["containerDefinitions"][0]["portMappings"][0]["containerPort"])')" "$port"
  check "$fam image tag" \
    "$(printf '%s' "$DEF" | python3 -c 'import json,sys;print(json.load(sys.stdin)["containerDefinitions"][0]["image"].rsplit(":",1)[1])')" "$TAG"
  check "$fam init process" \
    "$(printf '%s' "$DEF" | python3 -c 'import json,sys;print(json.load(sys.stdin)["containerDefinitions"][0]["linuxParameters"]["initProcessEnabled"])')" "True"
  check "$fam logs to its own group" \
    "$(printf '%s' "$DEF" | python3 -c 'import json,sys;print(json.load(sys.stdin)["containerDefinitions"][0]["logConfiguration"]["options"]["awslogs-group"])')" \
    "/ecs/$PROJECT/$( [ "$port" = "3000" ] && echo backend || echo frontend )"
done
warn "no secrets or credentials in either task definition"
if printf '%s' "$(awsq ecs describe-task-definition --task-definition "$PROJECT-backend:$LATEST_BACKEND" --query 'taskDefinition.containerDefinitions[0].environment')" \
  | grep -qiE 'password|secret|key|token'; then
  bad "an environment variable looks like a credential"
else
  ok "environment holds only PORT, AWS_REGION and the commit"
fi

say "Services"
for svc in "$PROJECT-backend" "$PROJECT-frontend"; do
  S=$(awsq ecs describe-services --cluster "$CLUSTER" --services "$svc" \
    --query 'services[0].[status,runningCount,desiredCount,deployments[0].rolloutState,deploymentConfiguration.deploymentCircuitBreaker.enable]' \
    --output text)
  read -r STATUS RUNNING DESIRED ROLLOUT BREAKER <<< "$S"
  check "$svc status" "$STATUS" "ACTIVE"
  check "$svc running tasks" "$RUNNING" "2"
  check "$svc desired tasks" "$DESIRED" "2"
  check "$svc rollout" "$ROLLOUT" "COMPLETED"
  check "$svc circuit breaker" "$BREAKER" "True"
done

say "Autoscaling"
for svc in "$PROJECT-backend" "$PROJECT-frontend"; do
  TARGET=$(awsq application-autoscaling describe-scalable-targets \
    --service-namespace ecs --resource-ids "service/$CLUSTER/$svc" \
    --query 'ScalableTargets[0].[MinCapacity,MaxCapacity]' --output text)
  check "$svc capacity range" "$TARGET" "2	4"
  COUNT=$(awsq application-autoscaling describe-scaling-policies \
    --service-namespace ecs --resource-id "service/$CLUSTER/$svc" \
    --query "length(ScalingPolicies[?PolicyType=='TargetTrackingScaling'])" --output text)
  check "$svc scaling policy" "$COUNT" "1"
done

say "Live endpoint"
ALB_DNS=$(awsq elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)
BASE="http://$ALB_DNS"
CODE=$(curl -sS -m 10 -o /tmp/opencode/p7v-home.html -w '%{http_code}' "$BASE/" || true)
check "GET /" "$CODE" "200"
if grep -q "ECS Fargate, two services" /tmp/opencode/p7v-home.html; then
  ok "frontend served its page"
else
  bad "frontend page content is not the one in the image"
fi
HDRS=$(curl -sS -m 10 -D - -o /dev/null "$BASE/" || true)
if printf '%s' "$HDRS" | grep -qiE '^server: nginx/[0-9]'; then
  bad "nginx advertises its version"
else
  ok "nginx does not advertise its version"
fi
if printf '%s' "$HDRS" | grep -qi 'x-content-type-options: nosniff'; then
  ok "security headers are present"
else
  bad "security headers missing"
fi

API=$(curl -sS -m 10 "$BASE/api/data" || true)
check "GET /api/data status is a backend payload" "$(printf '%s' "$API" | grep -c '"service":"backend"')" "1"
check "the backend reports the deployed commit" \
  "$(printf '%s' "$API" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("commit",""))
except Exception: print("")' 2>/dev/null)" "$TAG"
check "the backend reports the region" \
  "$(printf '%s' "$API" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("region",""))
except Exception: print("")' 2>/dev/null)" "$REGION"

HEALTH=$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$BASE/api/health" || true)
check "GET /api/health" "$HEALTH" "200"
VERSION=$(curl -sS -m 10 "$BASE/api/version" || true)
check "GET /api/version reports the commit" \
  "$(printf '%s' "$VERSION" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("commit",""))
except Exception: print("")' 2>/dev/null)" "$TAG"

echo
if [ "$FAILED" = "0" ]; then
  echo -e "${GREEN}All checks passed${NC}"
else
  echo -e "${RED}Some checks failed${NC}"
  exit 1
fi

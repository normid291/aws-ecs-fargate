#!/usr/bin/env bash
# Creates everything this project needs that a human must create: the OIDC
# trust into GitHub, the role that lets Action push images, and the role ECS
# uses to start a task. IAM writes are blocked for the agent, so this is run by
# you. Safe to run twice: every create is preceded by a lookup.
set -euo pipefail

export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

cd "$(dirname "$0")/.."

if [ -z "${GITHUB_REPO:-}" ]; then
  # Default to the repository this directory is, not a hardcoded guess.
  ORIGIN=$(git config --get remote.origin.url 2>/dev/null || true)
  if [ -n "$ORIGIN" ]; then
    GITHUB_REPO=$(printf '%s' "$ORIGIN" | sed -E 's#^(git@|https://)github.com[:/]##; s#\.git$##')
  fi
fi
if [ -z "${GITHUB_REPO:-}" ]; then
  echo "Set GITHUB_REPO=owner/name, e.g. GITHUB_REPO=normid291/aws-ecs-fargate ./iam/create-roles.sh"
  exit 1
fi

REGION="${AWS_REGION:-eu-west-2}"
PROJECT="aws-ecs-fargate"
PROVIDER_URL="token.actions.githubusercontent.com"
GITHUB_ROLE="GitHubActionsEcrRole"
EXEC_ROLE="EcsTaskExecutionRole"
BACKEND_REPO="backend-api"
FRONTEND_REPO="frontend-web"

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
say "Account $ACCOUNT_ID, region $REGION, repository $GITHUB_REPO"

# ---------------------------------------------------------------------------
say "OIDC provider"
PROVIDER_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${PROVIDER_URL}"
if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN" >/dev/null 2>&1; then
  ok "already exists, reusing it"
else
  # Read the thumbprint from the certificate the host presents today rather
  # than copying a stale constant out of a tutorial.
  THUMBPRINT=$(
    openssl s_client -servername "$PROVIDER_URL" -connect "${PROVIDER_URL}:443" -showcerts </dev/null 2>/dev/null \
      | openssl x509 -fingerprint -noout -sha1 \
      | sed 's/^.*=//; s/://g'
  )
  if [ -z "${THUMBPRINT:-}" ]; then
    bad "could not read the TLS certificate, check network access"
    exit 1
  fi
  aws iam create-open-id-connect-provider \
    --url "https://${PROVIDER_URL}" \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list "$THUMBPRINT" >/dev/null
  ok "created, thumbprint ${THUMBPRINT:0:16}..."
fi

# ---------------------------------------------------------------------------
say "GitHub Actions role for ECR"
# GitHub embeds immutable numeric IDs in the subject, so the tutorial form
# repo:owner/name:ref:refs/heads/main never matches. Both spellings are
# allowed, both exact, both pinned to main, neither a wildcard.
SUBJECT_SHORT="repo:${GITHUB_REPO}:ref:refs/heads/main"
SUBJECT_IMMUTABLE=""
if command -v gh >/dev/null 2>&1; then
  OWNER_ID=$(gh api "repos/${GITHUB_REPO}" --jq '.owner.id' 2>/dev/null || true)
  REPO_ID=$(gh api "repos/${GITHUB_REPO}" --jq '.id' 2>/dev/null || true)
  if [ -n "${OWNER_ID:-}" ] && [ -n "${REPO_ID:-}" ]; then
    OWNER="${GITHUB_REPO%%/*}"
    NAME="${GITHUB_REPO##*/}"
    SUBJECT_IMMUTABLE="repo:${OWNER}@${OWNER_ID}/${NAME}@${REPO_ID}:ref:refs/heads/main"
  fi
fi
if [ -z "$SUBJECT_IMMUTABLE" ]; then
  warn "gh is unavailable, allowing only the short subject"
  SUBJECTS="\"${SUBJECT_SHORT}\""
else
  ok "subject ${SUBJECT_IMMUTABLE}"
  SUBJECTS="\"${SUBJECT_SHORT}\", \"${SUBJECT_IMMUTABLE}\""
fi

cat > "$TMP/trust.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "${PROVIDER_ARN}" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": [${SUBJECTS}]
      }
    }
  }]
}
JSON

if aws iam get-role --role-name "$GITHUB_ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$GITHUB_ROLE" \
    --policy-document "file://$TMP/trust.json"
  ok "trust policy updated"
else
  aws iam create-role --role-name "$GITHUB_ROLE" \
    --assume-role-policy-document "file://$TMP/trust.json" \
    --description "GitHub Actions pushes this project's images to ECR" >/dev/null
  ok "created $GITHUB_ROLE"
fi
aws iam tag-role --role-name "$GITHUB_ROLE" --tags Key=Project,Value=$PROJECT Key=ManagedBy,Value=opencode >/dev/null 2>&1 || true

# GetAuthorizationToken has no resource level, everything else is scoped to
# the two repositories and nothing else.
cat > "$TMP/ecr-policy.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "Login",
      "Effect": "Allow",
      "Action": "ecr:GetAuthorizationToken",
      "Resource": "*"
    },
    {
      "Sid": "PushToThisProjectsRepositories",
      "Effect": "Allow",
      "Action": [
        "ecr:BatchCheckLayerAvailability",
        "ecr:InitiateLayerUpload",
        "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload",
        "ecr:PutImage",
        "ecr:BatchGetImage",
        "ecr:GetDownloadUrlForLayer"
      ],
      "Resource": [
        "arn:aws:ecr:${REGION}:${ACCOUNT_ID}:repository/${BACKEND_REPO}",
        "arn:aws:ecr:${REGION}:${ACCOUNT_ID}:repository/${FRONTEND_REPO}"
      ]
    }
  ]
}
JSON
aws iam put-role-policy --role-name "$GITHUB_ROLE" \
  --policy-name GitHubActionsEcrPush --policy-document "file://$TMP/ecr-policy.json"
ok "inline policy: login plus push to two repositories"

# ---------------------------------------------------------------------------
say "ECS task execution role"
if aws iam get-role --role-name "$EXEC_ROLE" >/dev/null 2>&1; then
  ok "already exists, reusing it"
else
  cat > "$TMP/ecs-trust.json" <<'JSON'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "ecs-tasks.amazonaws.com" },
    "Action": "sts:AssumeRole"
  }]
}
JSON
  aws iam create-role --role-name "$EXEC_ROLE" \
    --assume-role-policy-document "file://$TMP/ecs-trust.json" \
    --description "ECS pulls images and writes logs for this project" >/dev/null
  aws iam attach-role-policy --role-name "$EXEC_ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
  ok "created and attached AmazonECSTaskExecutionRolePolicy"
fi

echo
echo "Repository variables to set once:"
echo "  gh variable set AWS_ACCOUNT_ID --body $ACCOUNT_ID"
echo
echo "Next: ./deploy.sh"

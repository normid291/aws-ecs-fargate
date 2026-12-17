# aws-ecs-fargate

Two containers on ECS Fargate behind one Application Load Balancer: an Express
backend on port 3000 and an nginx frontend on port 8080. Images are built and
pushed by GitHub Actions over OIDC, tagged with the commit that produced them,
and `deploy.sh` only ever consumes what CI has already pushed.

Built as Project 7 of an AWS engineering series, where the brief was to
containerize a two service application, push the images to ECR, and run them on
ECS with an ALB in front.

**Status:** deployed and verified on 12 December 2026, re-verified on 15 December
2026 at commit `d96fff2`, and torn down on 17 December 2026. Everything below
was read back from the account and from the live load balancer while it ran. The
teardown record at the end says what the account reported afterwards.

## What it builds

```
                          internet
                             |
                +------------+-------------+
                |  aws-ecs-fargate-alb     |  HTTP 80, two AZs
                +------+-------------+-----+
             /api/*     |             |   everything else
            (priority 10)              |
                +------v-----+   +-----v------+
                | backend tg |   | frontend tg|
                | :3000      |   | :8080      |
                +------+-----+   +-----+------+
                       |               |
                +------v-----+   +-----v------+
                | Express x2 |   | nginx x2   |
                | 0.25 vCPU  |   | 0.25 vCPU  |
                +------------+   +------------+
```

The backend answers `/health`, `/api/health`, `/api/data`, `/version` and
`/api/version`. The frontend serves the page and, in a local compose run,
proxies `/api/` to the backend. In the deployed path the load balancer sends
`/api/*` straight to the backend target group, so that proxy block is never
exercised there. A button on the page calls `/api/data` through the ALB.

## Why this shape

The brief's own instructions do not work as written, and three constraints of
this account changed the design:

| Choice | Reason |
|---|---|
| Images are built in GitHub Actions, not by the deploy script | There is no Docker, podman or buildah on this machine, and every CodeBuild concurrency quota on the account is `0.0`. Something had to build them, and a hosted runner was the only option. |
| `deploy.sh` refuses to run with a dirty tree or off `origin/main` | The image tag is the commit SHA. If the tree does not match the commit, the deployed image does not match the code you are reading. |
| OIDC instead of access keys | The original workflow keeps `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in repository secrets. That is a long lived credential sitting in a third party. The role here is assumed per run and the trust is pinned to two exact subjects on `main`. |
| nginx listens on 8080 everywhere | The original listens on 8080 in `nginx.conf` and then maps container port 80 in the task definition and the target group, so the health check can never pass. Making the code, the image, the target group and the compose file all agree on 8080 removes the class of bug rather than one instance of it. |
| The compose-only proxy uses a variable upstream | With `proxy_pass http://backend:3000` nginx resolves the name at startup and exits if it is missing. On Fargate there is no `backend` DNS record, so the literal form crash loops the container before any health check runs. A variable upstream is resolved per request and a miss becomes a 502 on one path. |
| Default VPC, public subnets | No NAT gateway, so about 32 dollars a month saved. The tasks hold public IPs, which do cost, but less than a NAT. |
| Deployment circuit breaker with rollback | Without it a bad image replaces every task and stays that way. The original has no circuit breaker and no health check grace period. |

## Layout

```
app/backend/            Express service, unit tests, Dockerfile, lockfile
app/frontend/           static page, nginx.conf, Dockerfile
app/docker-compose.yml  local run, the only place the "backend" name exists
.github/workflows/      build, test, push both images to ECR over OIDC
iam/create-roles.sh     GitHub OIDC push role and ECS execution role
deploy.sh               dispatch the build, create cluster, ALB, services
verify.sh               about 50 reads back from AWS and the live endpoint
cleanup.sh              remove everything in dependency order, then verify
```

## Setup

1. Create the two IAM roles. IAM writes are denied to the tooling that built
   this, so this step is yours. It reuses the existing GitHub OIDC provider.

   ```bash
   ./iam/create-roles.sh
   gh variable set AWS_ACCOUNT_ID --body 390866253808
   ```

   `GitHubActionsEcrRole` can push to exactly `backend-api` and `frontend-web`
   and nothing else. `EcsTaskExecutionRole` carries the managed
   `AmazonECSTaskExecutionRolePolicy`.

2. Deploy.

   ```bash
   ./deploy.sh
   ```

   It refuses a dirty tree, ensures both ECR repositories with scan on push and
   a 10 image lifecycle rule, creates the log groups with 7 day retention,
   ensures the cluster, both security groups, the ALB, both target groups and
   the `/api/*` listener rule, registers both task definitions, creates both
   services with two tasks each, sets CPU target tracking at 70 percent between
   2 and 4 tasks, waits for stability and then smoke tests the ALB. Every step
   looks before it creates, so a rerun updates rather than duplicates.

3. Read it back.

   ```bash
   ./verify.sh
   ```

## What it creates

| Group | Resources |
|---|---|
| Image store | `backend-api` and `frontend-web`, scan on push, AES256, keep the 10 most recent images |
| Logs | `/ecs/aws-ecs-fargate/backend` and `/frontend`, 7 day retention |
| Compute | Cluster `aws-ecs-fargate`, Fargate only, four tasks at 0.25 vCPU and 512 MB |
| Network | Two security groups in the default VPC. The ALB group opens 80 to the world; the task group opens 3000 and 8080 to the ALB group only, with no world ingress. |
| Edge | One internet facing ALB across two AZs, listener on 80, default action to the frontend group, `/api/*` rule at priority 10 to the backend group |
| Services | `aws-ecs-fargate-backend` and `-frontend`, 2 desired, circuit breaker with rollback, 60 second health check grace, `initProcessEnabled` |
| Scaling | Target tracking on average CPU at 70, minimum 2, maximum 4, per service |

Every resource carries `Project=aws-ecs-fargate` and `ManagedBy=opencode` where
the API supports tags.

## Proof, from the account

| Check | Result |
|---|---|
| Live page | `200` on `http://aws-ecs-fargate-alb-1180078368.eu-west-2.elb.amazonaws.com/`, body is the page in the image |
| Live API | `/api/data` returns `service: backend`, `region: eu-west-2`, and the deployed commit `d96fff2` |
| Backend commit trace | `/api/version` and `/api/data` both report `d96fff27755303f6952c47aa513581e3ad89b001` |
| Task definitions | revisions 5 and 5, `256` CPU, `512` memory, `initProcessEnabled true`, log group per service, image tag is the commit |
| Services | both `ACTIVE`, 2 running of 2 desired, rollout `COMPLETED`, circuit breaker `True` |
| Targets | 2 healthy of 2 in each target group |
| ALB | `internet-facing`, 2 AZs, listener 80, default action is the frontend group, `/api/*` forwards to the backend group |
| Security groups | ALB group `sg-02a8bc9812b28b821` opens only 80; task group `sg-00d95c21c2c44f38e` opens 3000 and 8080 from that group only, zero world ingress |
| Images | backend 62,798,939 bytes, frontend 20,979,512 bytes, both single manifests |
| Image scan | backend `0` findings, frontend 12 critical, 70 high, 64 medium, 16 low, all OS packages in the base image |
| Logs | health checker requests answered `200`, no nginx errors, no resolver warnings |
| `verify.sh` | all checks passed |

## What the original project got wrong

| Problem | Effect |
|---|---|
| `nginx.conf` listens on 8080, the task definition maps `containerPort: 80`, and the target group uses port 80 | The frontend target group can never become healthy. This is the fatal one: the app would deploy and the ALB would return 503 forever. Confirmed against the original's own files. |
| `proxy_pass http://backend:3000` with a literal hostname | nginx resolves that name at startup and exits when it cannot. Fargate has no `backend` record, so the frontend container would crash loop even if the port were right. |
| Compose publishes `80:80` while nginx listens on 8080 | The documented local run is unreachable too, so the bug would not have been caught before deploying. |
| The workflow builds both images and never logs in or pushes | The green run proves nothing. Deployed services keep whatever was pushed by hand, which is how `:latest` drift starts. |
| Static `AWS_ACCESS_KEY_ID` and secret kept in repository secrets | A long lived credential in a third party, usable from anywhere until rotated. |
| Every image is tagged `:latest` | No way to say what is running, no way to roll back except rebuilding, and two deploys cannot be distinguished. |
| No circuit breaker, no health check grace period | A broken deploy replaces all tasks and stays broken; the rollout reports success because the tasks started. |
| Autoscaling only on the backend service | Load on the frontend has no scaling path. |
| Log groups are created with no retention | Logs accumulate forever, and the bill arrives months later. |
| Lifecycle policy appears in the learning objectives but not in any command | Repositories grow with every push. |
| `pg` is a dependency and nothing imports it | An unused driver in the image, more surface for advisories, slower builds. |

## What only a live run could teach

My own mistakes, found by running it:

1. The workflow's final step asked ECR for `DescribeImages` to prove the push,
   which the least privilege role deliberately does not allow. The run went red
   after both images had already been pushed. It now prints the digests the build
   action returns, which proves the same thing without widening the role.
2. `ensure_tg` echoed its "ok" line to stdout and then printed the ARN, and the
   caller captured stdout. The listener was created with terminal colour codes
   glued into `--default-actions` and AWS rejected it. Progress now goes to
   stderr.
3. The first `CreateCluster` failed with `Unable to assume the service linked
   role` even though `AWSServiceRoleForECS` existed. It had been created in the
   same second; a rerun worked.
4. `create-cluster --settings name=containerInsights,value=enabled` was accepted
   and the cluster came back with an empty settings list. Two
   `UpdateClusterSettings` calls in CloudTrail succeeded; the cluster still
   reports no settings, while a
   `/aws/ecs/containerinsights/aws-ecs-fargate/performance` log group with 29
   streams appeared, so insights did collect for a period and then stopped. The
   account level setting for this user is `disabled`, which is the state it
   settles in. The scripts now report that rather than asserting a value the
   cluster does not report, and the teardown removes that log group too.
5. My verifier compared one group ID against two copies of it, because the query
   returned one pair per port rule on a single tab joined line. Fixed by
   splitting before sorting.
6. The reported task ID carried a suffix from the metadata URI path, so it did
   not match `list-tasks`. Now only the 32 hex characters are taken.
7. Scan on push was configured from the first push and `imageScanStatus` stayed
   null. `docker/build-push-action` defaults provenance and SBOM attestations on,
   which makes the push an OCI image index, and ECR basic scanning skips manifest
   lists. Turning both off produced a single manifest and both scans completed.

## Cost

Prices for `eu-west-2`, at the time of writing. None of this is free tier.

| Piece | Rate | Monthly if left running |
|---|---|---|
| ALB | ~$0.0225/hr plus LCU charges | ~$16 plus traffic |
| Fargate, 4 tasks at 0.25 vCPU and 512 MB | ~$0.0494/hr | ~$36 |
| Public IPv4 on those four tasks | ~$0.02/hr | ~$15 |
| ECR storage and 7 day logs | pennies | under $1 |

About 0.09 dollars an hour, roughly 67 dollars a month for a two service demo
that mostly idles, and autoscaling to four tasks each can roughly double the
Fargate line. The teardown is part of the project for that reason.

There is no NAT gateway and no RDS. Both would have added cost without changing
what the brief asks for.

## Limitations

- HTTP only. There is no certificate and no HTTPS listener; adding ACM and a 443
  listener is another few dollars and out of scope for this brief.
- One environment, one region. Names are prefixed rather than parameterised, so
  a second environment means a second checkout with a different prefix.
- Tasks run in public subnets with public IPs, because there is no NAT. The
  security groups keep the container ports off the internet, but this is not a
  private network design.
- Container Insights is off in the end. The account setting for this user is
  `disabled`, the cluster reports no settings, and a performance log group that
  was briefly written to has since been removed with the cluster. There are no
  per task CPU and memory graphs beyond the basic ECS metrics.
- Scaling is on CPU only. There is no request count or queue depth signal.
- No secrets. Nothing in this app needs one, which is why the task definitions
  hold only `PORT`, `AWS_REGION` and the commit. A real app would want Secrets
  Manager and a task role with a narrow policy.
- The frontend image carries 12 critical and 70 high findings in base OS packages
  (`openssl`, `curl`, `libxml2`, `brotli`, `zlib`). They are fixed by rebuilding
  on a patched nginx base, or by moving to a distroless or scratch image.
- No WAF, no request logging at the ALB, no tracing. The brief stops at the
  running stack.

## Teardown

```bash
./cleanup.sh          # asks you to type aws-ecs-fargate first
./cleanup.sh --yes    # no prompt
```

It scales both services to zero, deletes them, waits for the tasks to release
their network interfaces, deletes the cluster, the ALB, both target groups, both
security groups with retries, both repositories with their images, the two
service log groups and any Container Insights log group for the cluster, then
reads the account back and fails if anything survived.

It deliberately leaves the two IAM roles, and prints the four commands that
remove them when you want them gone.

**Record:** run on 17 December 2026. The account was read back afterwards, not
taken from the script's own output:

| Check | After teardown |
|---|---|
| ECS cluster | record `INACTIVE`, 0 services, 0 running tasks |
| ECS services, tasks, autoscaling targets | none |
| Task definitions | 0 active |
| Load balancers, target groups | 0 and 0 in `eu-west-2` |
| Network interfaces, elastic IPs | 0 and 0 |
| Security groups | only `default`, `sg-08af33420fb08593d` |
| ECR repositories | 0 |
| CloudWatch log groups | 0 in the region |
| Load balancer DNS | no longer resolves |
| IAM roles | both still present, intentionally |

One leftover turned up and was removed: Container Insights writes to
`/aws/ecs/containerinsights/aws-ecs-fargate/performance`, outside the `/ecs`
prefix the first version of this script knew about, and it survived the run with
6 MB across 29 streams. `cleanup.sh` now deletes that group by prefix and asserts
it is gone.

## Tools

Amazon ECS on Fargate, Amazon ECR, Elastic Load Balancing (Application Load
Balancer), CloudWatch Logs, IAM with an OIDC identity provider, EC2 security
groups and the default VPC. GitHub Actions with `docker/build-push-action` v6,
`docker/setup-buildx-action` v3, `aws-actions/configure-aws-credentials` v6 and
`aws-actions/amazon-ecr-login` v2. Node.js 22, Express 4.22.3, nginx 1.27
unprivileged Alpine image, Docker Compose for the local run. AWS CLI 2.40.3,
GitHub CLI 2.45.0, git, bash, curl, python3.

## Deployment record

Read back from the account and the live endpoint on 12 and 15 December 2026.

| Item | Value |
|---|---|
| Region | `eu-west-2` |
| Account | `390866253808` |
| Commit deployed | `d96fff27755303f6952c47aa513581e3ad89b001` |
| URL | `http://aws-ecs-fargate-alb-1180078368.eu-west-2.elb.amazonaws.com/` |
| ALB | `aws-ecs-fargate-alb`, `65b35405c1bf476b` |
| Cluster | `arn:aws:ecs:eu-west-2:390866253808:cluster/aws-ecs-fargate`, 4 running tasks |
| Task definitions | `aws-ecs-fargate-backend:5`, `aws-ecs-fargate-frontend:5` |
| Repositories | `390866253808.dkr.ecr.eu-west-2.amazonaws.com/backend-api`, `/frontend-web` |
| Security groups | ALB `sg-02a8bc9812b28b821`, tasks `sg-00d95c21c2c44f38e` |
| Subnets | `subnet-027d37a852747c6a6`, `subnet-0dfc58d8a0943ee0c` |
| Build runs | `49512124685` at 47 seconds, `49510030523` at 43 seconds, both green |

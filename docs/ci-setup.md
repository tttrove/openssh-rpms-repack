# CI 配置与平台说明

## GitLab CI

仓库通过 `.gitlab-ci.yml` 配置流水线。流水线只在定时任务、网页手动运行或 API 触发时执行，普通代码推送不会触发同步。

### 项目变量

在 GitLab 项目的 **Settings → CI/CD → Variables** 配置：

| 变量 | 说明 |
|---|---|
| `GITLAB_TOKEN` | 项目访问令牌，需要 `api` 权限，用于创建 Release 和上传资产；建议勾选 Masked。未配置时脚本回退使用 `CI_JOB_TOKEN`。 |
| `GITHUB_TOKEN` | 可选，只读访问 GitHub 公开仓库即可，用于避免 GitHub API 限流。 |

### 定时任务

在 **CI/CD → Pipeline schedules** 新建：

- Ref：`main`
- Cron：`0 10 * * *`
- 时区：`Asia/Shanghai`（UTC+8，北京时间；GitLab 不接受 `CST` 缩写）

也可以在 **CI/CD → Pipelines → Run pipeline** 手动触发，并填写 `UPSTREAM_TAG`、`ASSET_PATTERN`、`FORCE`、`DOWNLOAD_JOBS`、`GITHUB_DOWNLOAD_PREFIX`。

### 本地发布到 GitLab

先以 `DRY_RUN=true` 确认 `dist/` 产物，再带上以下变量运行：

```bash
GITLAB_TOKEN=<api token> \
TARGET_PROJECT_ID=7771 \
GITLAB_API_URL=https://scm.microvideo.cn/gitlab/api/v4 \
GITLAB_PROJECT_URL=https://scm.microvideo.cn/gitlab/shiyaof/openssh-rpms-repack \
UPSTREAM_REPO=boypt/openssh-rpms \
bash scripts/sync-upstream.sh
```

### Runner 与网络

- 使用 Docker executor，`image` 为 `ubuntu:22.04`。
- `GITHUB_DOWNLOAD_PREFIX=https://gh-proxy.org/` 只作用于 GitHub Release 资产下载地址，留空表示直连。
- `DOWNLOAD_JOBS` 控制并发下载数，默认 4。

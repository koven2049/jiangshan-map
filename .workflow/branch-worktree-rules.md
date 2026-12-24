# 分支与 Worktree 规则

## 1. 选工作目录

- **直接做**：只读分析、仅改文档、配置或资源。源代码和测试的小改，主目录干净、
  一笔提交能收尾且无需隔离时，直接在主分支做。验证后立即提交，有远程就推送。
- **用 worktree**：改代码或测试时，主目录有他人改动、预计多笔提交、多个 agent 并行写代码、
  需要干净部署源或拿不准时，为任务单开工作树。子工程即使约定直推主分支，也先隔离再合并。
- **harness 根仓**：直接提交到 `main` 并推送。下文主分支名以各仓实际设置为准。

## 2. 开工与隔离

每个独立开发任务用一棵工作树，只做本任务。同一任务的子 agent 共享主会话工作树，
按 `implement.md` 划分文件。切分支前确认没有在途写入，工作区干净。

1. 用 `git status --short` 查改动。有他人改动时先确认归属再更新主目录，保留他人工作。
   有远程时执行 `git fetch --prune`，确认归属后快进更新主分支，从最新主分支起步。
2. 运行 `git worktree prune`、`git worktree list` 和 `git branch --merged <基准>`，有远程用
   `origin/<主分支>`，否则用本地主分支。按第 3 节核实后，只清理已合并、已验收且干净的残留。
   其余保留并报告。
3. 用 `git check-ignore -v .worktree/` 确认仓内 `.gitignore` 已覆盖该目录（不要用
   `grep '^\.worktree'`，会误命中 `.worktrees/` 旧条目）；改名时同步各仓忽略规则。
   在仓库根目录执行 `git worktree add ../.worktree/<仓库>-wt-<简述> -b <类型>/<简述>`。
   类型用 `feat`、`fix` 或 `task`，简述用 kebab-case，最长 20 字符。
4. 验证或部署前按工程约定补齐所需配置。开发和部署源工作树都禁止复制生产标记 `config/env`。

## 3. 提交、发布与清理

任一步失败，保留现场，先自行排查。只暂停依赖该步的操作。直做时跳过建分支、合并和工作树清理。

### 提交与回报

- 按 `AGENTS.md` 的粒度和格式提交。确需单独回滚、分步迁移或分开协作时可拆分。
  标题写清改了什么。用 `git status --short --untracked-files=all` 查漏，逐项 `git add -- <本次文件>`，
  禁用 `-A` 和 `.`。用 `git diff --cached --check` 和 `git diff --cached` 核对范围、内容和敏感信息。
- 提交后用 `git show --stat` 核对交付清单，记录完整 SHA。已分步提交就核对整段差异和末次 SHA，
  避免重复提交。再查暂存、未暂存和未跟踪文件，确认本任务无遗漏。
- 每个里程碑完成时用白话汇报成果和验证结果，附仓库名、提交或 PR 链接，说明合并和上线状态。
  仅本地提交时给短 SHA。发完继续，最后一次并入最终交接。

### 合并与推送

- 推送前核对待发布的文件清单，特别检查 `config/*.json`、日志和缓存。
  按工程约定直推、在更新后的主分支本地合并再推送，或推送任务分支并等待 PR 实际合并。
- 重新获取远端主分支，用 `git merge-base --is-ancestor` 依次确认任务提交已进入发布提交、
  发布提交已进入远端主分支。squash 或 rebase 后保留原 SHA，核对合并差异覆盖本次任务，
  用实际合入的 SHA 验证。无发布远程时核对本地主分支包含任务提交。

最小闸门（做本地合并或 PR 合并时，这些是断言，失败即停）：

```bash
set -eu
task_sha=$(git rev-parse HEAD)                          # 任务分支或工作树里
cd '<主检出>'
test "$(git branch --show-current)" = "<主分支>"
git pull --ff-only origin "<主分支>"
release_sha=$(git rev-parse HEAD)                       # 本次准备部署的主分支版本
git merge-base --is-ancestor "$task_sha" "$release_sha"
git push origin "<主分支>"
test -z "$(git status --porcelain --untracked-files=all)"
```

### 部署与验证

两台可信开发机均可发版，按同一发布提交核验。对标准目录部署，把以下 `release` 对象加入
[任务验收计划](implement.md#任务验收与续作)，使用 `python3 .workflow/delivery.py publish <任务名>`。
先将目标程序和验收脚本提交并推到指定分支，再从干净的发布提交运行 `run` 和 `publish`。

```json
{
  "release": {
    "branch": "main",
    "mode": "deploy",
    "files": ["src/app.py"],
    "probe": ["python3", "scripts/verify_live.py"]
  }
}
```

- `branch` 填实际发布分支，`files` 列出原样部署的关键文件。`deploy` 读标准
  `config/deploy.cfg` 的 `ssh_target` 和 `remote_path`。`deploy-local` 另填 `target`
  为已存在的绝对路径。远端需 Python 3.9+，发布用户需可写目标父目录。
- `probe` 由项目提供，从 `HARNESS_RELEASE_TARGET` 取得目标，检查业务结果及运行版本。
  成功退出并在标准输出最后一个非空行给出运行中的完整 Git SHA。只读磁盘版本文件或
  回显本地 HEAD 都不能证明进程已换新。无版本接口、使用镜像或自有发布流程时，沿用下方等效证据，
  缺少证据时明确记录未验证。
- 发布前核对本地、检查记录及远端分支 SHA，目标端加互斥锁。首次记录或部署脚本、排除清单
  改变时先预演。检测到受保护路径则停止。部署成功后按提交逐项核对文件哈希并执行线上探针。
  同一目标不自动回退到旧版。同版本重试只复核，已确认需重发用 `--repair`，中断后先用
  `--confirm` 只核验。目标旁的 `.目录名.release-lock` 由系统锁协调，进程退出即释放，
  保留目录。成功版本记录在 `.目录名.release-revision`。直接调用原脚本不经过这层校验。

- **默认上线。** 改动完成即提交、推送、部署并线上验证，不要停在“改完本地”。只有用户明确说别动
  （“先别提交”“不用上线”等）或遇到需要用户裁决的严重问题才停。Claude Code 由
  `guardrails/delivery_gate.py` 的 Stop hook 兜底：本次会话改过的仓库有未提交、未推送或有部署
  入口却没跑部署命令，会拦下继续干；用户明确豁免的项自动放行。
- 推送后默认按 `manage-sh` 和项目契约部署。纯文档、仅本地改动、无部署目标或用户暂缓时说明原因。
  部署失败保留已推送的提交，报告原因和修复方案。
- 部署源须干净，HEAD 等于发布 SHA。主目录有他人改动时用本任务的干净工作树。
  同机用 `deploy-local`，跨机先检查目标再用 `deploy`。遵守工程生产限制。
  这些同样是断言：

  ```bash
  set -eu
  cd '<本次发布的部署源>'
  test "$(git rev-parse HEAD)" = "$release_sha"
  test -z "$(git status --porcelain --untracked-files=all)"
  ```

- 同步代码和依赖清单，保护数据、日志、配置、密钥、挂载卷、上传物和运行缓存。
  rsync 必用 `.rsync-exclude`，禁用 `--delete-excluded` 和无排除表的 `--delete`。
  核对源端应同步的配置齐全，避免误删目标文件。首次部署或排除表变更先 dry-run，
  清单出现 `runtime/`、`logs/`、`config/` 等受保护路径时先修正排除表。
- 核对运行版本与发布提交，可用完整 SHA、镜像摘要或构建标识。rsync 可对照产物哈希并确认进程已加载。
  HTTP 服务检查健康探针和一个关键只读接口的业务结果，其他工程跑既有只读状态或功能检查。
  无法核实版本时明确报告“生产版本未验证”。

### 清理

适用检查全部通过后，回到主目录，用 `git worktree remove <路径>` 和 `git branch -d <分支>`
清理本任务已合并的工作树和分支。用 `git worktree list`、`git branch --list` 复核。
PR 待合并、验收待定或删除失败时保留现场并报告，禁止强删。

## 4. trade-system 共享环境

工作树的 `.venv` 软链到主检出的 `.venv`，测试用 `PYTHONPATH=src .venv/bin/pytest`。
为避免共享环境指向删除后的目录，工作树内禁用 `uv run`、`uv sync` 和
`manage.sh init|rebuild|start|deploy`。可运行 `check` 和 `status`。

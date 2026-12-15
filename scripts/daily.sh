#!/bin/bash
# ai-feed 每日自动管线：抓取 → LLM 摘要 → 生成 HTML → 部署 GitHub Pages → 推送飞书
# 由 LaunchAgent 定时触发（或手动 bash scripts/daily.sh）
# PATH/HOME 由外层 wrapper 注入；不 set -e，单步失败不阻断后续

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG="${AI_FEED_LOG:-/tmp/ai-feed-daily.log}"
MARKER="$REPO_DIR/data/.last-success-date"

# 当天已成功跑完则跳过（防止 RunAtLoad 开机补跑与 11:00 定时跑重复烧钱）
TODAY_MARKER="$(date +%Y-%m-%d)"
if [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$TODAY_MARKER" ]; then
  echo "=== $(date) 今天已成功运行过，跳过 ===" >> "$LOG"
  exit 0
fi

# 并发锁（2026-11-15 加）：RunAtLoad/定时/手动补推可能重叠启动（当天实测 launchd 重登记触发一趟、
# 手动 LOOKBACK 补推一趟，两实例并发跑 git）。mkdir 原子抢锁；持锁 PID 已死则清陈锁重进。
LOCK_DIR="$REPO_DIR/data/.daily-lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  LOCK_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
  if [ -n "$LOCK_PID" ] && kill -0 "$LOCK_PID" 2>/dev/null; then
    echo "=== $(date) 已有实例（PID $LOCK_PID）在跑，本次跳过 ===" >> "$LOG"
    exit 0
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null || { echo "=== $(date) 并发锁清理后仍拿不到，跳过 ===" >> "$LOG"; exit 0; }
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT

# git 直连 GitHub 会被间歇性掐断：lowSpeed 让卡死的传输 60s 内自行中断，交给 retry 重试
# 全局配置了代理 http://127.0.0.1:7890（ClashX Pro）；若本次运行时代理未启动，则临时降级直连
GIT_NET_OPTS=(-c http.lowSpeedLimit=1 -c http.lowSpeedTime=60)
if ! nc -z -w 2 127.0.0.1 7890 2>/dev/null; then
  echo "[warn] 代理 127.0.0.1:7890 未运行（ClashX Pro 没开？），本次直连 GitHub" >> "$LOG"
  GIT_NET_OPTS+=(-c http.https://github.com.proxy=)
fi

# 重试辅助：retry <最大次数> <初始等待秒> <命令...>，等待时间翻倍递增（30→60→120...）
retry() {
  local max=$1 delay=$2 attempt=1
  shift 2
  while [ "$attempt" -le "$max" ]; do
    if "$@" >> "$LOG" 2>&1; then return 0; fi
    echo "[retry] 第 ${attempt}/${max} 次失败，${delay}s 后重试" >> "$LOG"
    sleep "$delay"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
  return 1
}

# 看门狗：run_timed <秒> <命令...> —— macOS 无 timeout(1)，借 perl 的 alarm 实现（定时器跨 exec 仍有效）。
# 2026-08-22 事故：prepare-feed.js 因超时 socket 未释放挂死 2 天，launchd 视任务为运行中，
# 后续每天的定时触发全被跳过。任何 node 步骤挂死最多卡到上限，由上层按失败处理。
run_timed() {
  local secs=$1; shift
  perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
}

# 统计 feed.json 里的条目数（文件损坏/不存在返回 0）
feed_count() {
  node -e "try{const f=require('$REPO_DIR/data/feed.json');console.log(Array.isArray(f.items)?f.items.length:0)}catch(e){console.log(0)}"
}

echo "=== $(date) ===" >> "$LOG"

# 1. 同步远端。2026-09-01 死链事故：上次 pull --rebase 因 feed.json 冲突中途挂起，
#    之后每天 commit 都落在 detached HEAD 上、push 全报 "not currently on a branch"，
#    但飞书照推 → 推了 Pages 上不存在的链接。开跑前先清残留状态，并让冲突自动化解。
echo "[1/6] git pull..." >> "$LOG"
cd "$REPO_DIR"
if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
  echo "[1/6] 清理上次残留的 rebase 状态" >> "$LOG"
  git rebase --abort >> "$LOG" 2>&1 || rm -rf .git/rebase-merge .git/rebase-apply
  git reset >> "$LOG" 2>&1   # 清掉可能残留的 unmerged index（feeds.json 等摘要库未跟踪，不受影响）
fi
if ! git symbolic-ref -q HEAD > /dev/null; then
  echo "[1/6] HEAD 游离，切回 main（保留当前 commit）" >> "$LOG"
  git checkout -B main >> "$LOG" 2>&1
fi
git checkout -- data/feed.json 2>/dev/null
# -X theirs：冲突取本地版本。feed.json 是抓取缓存，下一步会全量重写，内容无关紧要，关键是别让 rebase 挂起
# --autostash：2026-12-15 事故——12-14 改的 SKILL.md/sources.json/脚本一直没提交，工作区有未暂存
# 改动时 rebase 直接报 "You have unstaged changes"，push 连败 5 次、飞书断更。autostash 会把
# 未提交改动暂存并在 rebase 后弹回（弹回冲突时留在 stash 里并打日志，不会挂起管线）。
retry 3 30 run_timed 600 git "${GIT_NET_OPTS[@]}" pull --rebase -X theirs --autostash origin main \
  || echo "[1/6] git pull FAILED（已重试 3 次，继续执行，但可能与远端分叉）" >> "$LOG"

# 2. 抓取原始 RSS（无 API）。抓到 0 条几乎必为网络中断，重试 3 次仍为 0 则中止整条管线
echo "[2/6] prepare-feed..." >> "$LOG"
FETCH_OK=0
for attempt in 1 2 3; do
  run_timed 1200 node scripts/prepare-feed.js >> "$LOG" 2>&1 \
    || echo "[watchdog] prepare-feed 1200s 超时被杀（结果以 feed.json 现状为准）" >> "$LOG"
  N=$(feed_count)
  if [ "$N" -gt 0 ]; then FETCH_OK=1; break; fi
  echo "[2/6] 第 ${attempt}/3 次抓到 0 条，疑似网络中断" >> "$LOG"
  [ "$attempt" -lt 3 ] && sleep 60
done
if [ "$FETCH_OK" -ne 1 ]; then
  echo "[abort] 连续 3 次抓取 0 条，中止本次管线（不生成空报告、不部署、不推飞书），待下次定时任务重试" >> "$LOG"
  exit 1
fi
echo "[2/6] 抓到 ${N} 条" >> "$LOG"

# 3. LLM 摘要
echo "[3/6] summarize..." >> "$LOG"
# 3600s：glm-4.5-flash 免费档强制串行+3s 间隔，24 条实测约 38 分钟，1800s 看门狗天天误杀（2026-11-06）
run_timed 3600 node scripts/summarize.js >> "$LOG" 2>&1 || echo "[3/6] summarize FAILED（或 3600s 看门狗超时）" >> "$LOG"

# 4. 生成 HTML
echo "[4/6] generate-html..." >> "$LOG"
run_timed 300 node scripts/generate-html.js >> "$LOG" 2>&1 || echo "[4/6] generate-html FAILED（或 300s 看门狗超时）" >> "$LOG"

# 5. 部署 GitHub Pages（docs/ + feed.json）
echo "[5/6] deploy..." >> "$LOG"
TODAY=$(date +%Y-%m-%d)
git add docs/ data/feed.json >> "$LOG" 2>&1
git commit -m "auto: feed report ${TODAY}" >> "$LOG" 2>&1 || echo "[5/6] nothing to commit" >> "$LOG"
# HEAD:main 显式指定目标分支：即使 HEAD 游离也能推上去，不再报 "not currently on a branch"
# 2026-11-04~06 事故：本地一趟跑数小时时，GitHub Actions 每 6h 的 feed.json 提交必然中途插队，
# push 报 "fetch first" 后原地重推永远失败（三天日报积压、飞书断更）。重试必须每次先 pull -X theirs 再 push。
# run_timed 600 给每次 git 网络操作兜底：lowSpeed 只能掐"传输中变慢"，掐不了代理握手阶段的长挂起
# （实测半死代理下单次 push 挂 3.5h，一整趟跑了 19h）。
push_with_sync() {
  run_timed 600 git "${GIT_NET_OPTS[@]}" pull --rebase -X theirs --autostash origin main >> "$LOG" 2>&1 \
    && run_timed 600 git "${GIT_NET_OPTS[@]}" push origin HEAD:main >> "$LOG" 2>&1
}
PUSH_OK=0
if retry 5 30 push_with_sync; then
  PUSH_OK=1
else
  echo "[5/6] git push FAILED（已重试 5 次；本地提交已保留，网络恢复后手动 git pull -X theirs + git push origin HEAD:main 即可）" >> "$LOG"
fi

# 6. 推送飞书（仅当第 5 步部署成功；push 没上去就推链接 = 推死链）
echo "[6/6] push-feishu..." >> "$LOG"
if [ "$PUSH_OK" = "1" ]; then
  run_timed 120 node scripts/push-feishu.js >> "$LOG" 2>&1 || echo "[6/6] push-feishu FAILED（或 120s 看门狗超时）" >> "$LOG"
else
  echo "[6/6] 跳过飞书推送：第 5 步部署未成功，推了也是死链。手动 git push 后补推：node scripts/push-feishu.js（日期标记仅在推送成功后写入，不会被挡）" >> "$LOG"
fi

# 全部步骤结束（含可能失败）后记录当天已运行，避免 RunAtLoad 重复触发
echo "$TODAY_MARKER" > "$MARKER"

echo "Done! $(date)" >> "$LOG"

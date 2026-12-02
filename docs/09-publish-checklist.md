# 09 公开/共享仓库前的检查清单

> 场景：把仓库交给队友（加协作者）或公开。**默认推荐私有仓库 + 协作者**，公开是下策。

## 一、先选共享方式

| 方式 | 风险 | 适用 |
|---|---|---|
| **私有仓库 + 邀请协作者**（推荐） | 低。仓库仍不公开，队友有读写权 | 队友有 GitHub 账号 |
| 私有仓库 + 只读协作者 | 低 | 队友只需要拉代码 |
| **公开仓库** | 中。任何人可搜索、fork，历史提交永久留存 | 确实要公开时 |

```bash
# 推荐做法：私有仓库加协作者
gh api -X PUT repos/<owner>/trae-pool-gateway/collaborators/<队友用户名> \
  -f permission=push

# 只读
gh api -X PUT repos/<owner>/trae-pool-gateway/collaborators/<队友用户名> \
  -f permission=pull
```

公开（谨慎）：

```bash
gh repo edit <owner>/trae-pool-gateway --visibility public --accept-visibility-change-consequences
```

## 二、公开前必须跑的审计

```bash
# 1. 凭证扫描（全历史，不只是 HEAD）
python3 work/audit-before-public.py

# 2. 业务信息扫描（租户名、企业 ID、本机路径、真实邮箱）
python3 work/audit-before-public2.py

# 3. 确认跟踪文件里没有凭证
git ls-files | grep -E '^(auths|data|backups)/|config\.json$|\.env$|\.key$|\.pem$'
# 期望：无输出

# 4. 复用纪律（含外呼白名单）
bash scripts/reuse-guard.sh
```

2026-12-03 的审计结果：全历史 0 处凭证、0 处租户信息、0 处本机路径（已通过）。

## 三、公开前要补齐的文件

| 文件 | 作用 | 状态 |
|---|---|---|
| `LICENSE.md` | MIT，并注明衍生自上游 MIT 项目 | ✅ |
| `SECURITY.md` | 声明不含凭证、部署禁忌、报告方式 | ✅ |
| `README.md` 顶部边界声明 | 说明"自用、不对外分发 Key、不分发额度" | ✅ |
| `.gitignore` | 覆盖 auths/data/.env/work | ✅ |

## 四、公开后要做的事

1. **确认 CI 没有 secret**：GitHub Actions 里不要放真实 token；本仓库 CI 只跑静态检查与沙箱场景
2. **关掉 fork 的凭证风险**：如果以后想用 Actions 跑真实账号，不要把 token 放进 repo secret 之外的任何地方
3. **盯 issue**：别人可能贴 token 求助，发现就删并提醒
4. **不要让仓库名带个人信息**：`trae-pool-gateway` 可以；避免 `你的名字-trae`

## 五、队友拿到仓库后的正确用法

```bash
git clone <仓库>
cd trae-pool-gateway
./scripts/install-hooks.sh          # 必做：装 pre-push 守卫
cp .env.example .env                # 按需改版本号
./scripts/install.sh                # 或 sudo（装成系统服务）
./scripts/healthcheck.sh
```

账号凭证**不要通过仓库传**，用加密渠道单独给；`auths/` 永远是本地生成、本地保存。

## 六、如果账号表已经通过聊天工具明文发过

明文密码经过 IM / 邮件 = 已经离开你的控制范围。建议：

1. 让对方**只保留自己需要的那几个号**，其余删除
2. 这批号用完后**改密码**（企业控制台可重置）
3. 以后只传 CSV 的加密压缩包（7z + 密码），密码走另一个渠道

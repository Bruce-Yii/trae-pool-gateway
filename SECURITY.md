# 安全策略

## 本仓库不含凭证

- `auths/`、`data/`、`config/config.json`、`.env`、`*.key`、`*.pem`、`work/` 全部 gitignored
- 安装时由 `scripts/install.sh` 生成随机 `api_key`，不入库
- 提交前由 `scripts/reuse-guard.sh` 阻断（pre-push + CI 双保险）
- 公开前做过全历史扫描：0 处 token / 密码 / 邮箱 / 租户信息泄漏（2026-12-03）

## 如果你 fork 或部署了本仓库

1. **不要把自己的 `auths/` 或 `config/config.json` 提交到任何仓库**
2. **不要把 7864/7865 暴露到公网**。面板与 API 同一个 Key，泄漏即等于交出号池
3. 面板能看凭证、删号、改配置 —— 只走本机或 tailnet
4. 备份 `auths/` 时加密，不要放同步盘 / 网盘

## 报告问题

这是自用级项目，不承诺 SLA。发现安全问题请开 issue 并**不要在 issue 里贴真实 token**，
用 `********` 代替。

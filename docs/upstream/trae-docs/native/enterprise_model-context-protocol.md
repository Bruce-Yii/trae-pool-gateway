<!-- source: https://docs.trae.cn/enterprise_model-context-protocol -->
<!-- crumb: 用户指南/个人设置/模型上下文协议  (MCP) -->
<!-- fetched: 2026-12-04T00:58:04+0800 -->

# 模型上下文协议  (MCP)

复制页面

通过模型上下文协议（Model Context Protocol，MCP），你可以将外部工具和服务连接至 TRAE 进行使用。

## 什么是 MCP？

Model Context Protocol (MCP) 是一种协议，它允许大型语言模型（LLMs）访问自定义的工具和服务。TRAE 中的智能体作为 MCP 客户端可以选择向 MCP Server 发起请求，以使用它们提供的工具。你可以自行添加 MCP Server，并添加到自定义的智能体中来使用。更多信息参阅 MCP 官方文档。

## 添加 MCP Server

在 TRAE 企业版控制台中，你可以添加 MCP Server。

### 支持的客户端

对于在 TRAE 企业版控制台中添加的 MCP Server，你可以在以下客户端或环境中使用它们：

- TraeWork 桌面版（云端环境）

- TraeWork 网页版

### 操作步骤

- 登录 TRAE 企业版控制台。

- 前往 个人设置 > MCP。

你将进入 MCP Server 管理面板。

- 点击右上角的 创建 按钮。

- 选择一种 MCP Server 创建方式：从市场添加、手动配置。

- 完成 MCP Server 配置。

    从市场添加
    手动配置

- 在 MCP 市场中，找到所需的 MCP Server。

- 点击右侧的 + 按钮。

- 在弹窗中填入 MCP Server 的配置信息。

提示

配置内容中的 env 信息（例如 API Key、Token、Access Key 等字段）须替换为真实信息。

- 点击 确认 按钮。

- 在 手动配置 弹窗中，填入 MCP Server 的配置内容。详情参考 MCP Server 配置说明。

提示

优先使用 NPX 或 UVX 配置，因为它们支持在无需全局安装的情况下直接运行 MCP Server，并自动完成依赖获取与版本解析，从而简化配置流程并降低环境冲突风险。

- 点击 确认 按钮。

### 了解更多

关于如何创建在 TraeWork 桌面版本地环境中运行的 MCP Server，参考添加 MCP Server。

## 管理 MCP Server

在 TRAE 企业版控制台的 MCP Server 管理面板中，你可以启用或禁用 MCP Server。

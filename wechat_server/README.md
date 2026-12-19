# 微信公众号 → 中育云笔记服务（个人订阅号版）

每个关注公众号的微信号（OpenID）可绑定一个中育学生账号。绑定后，直接在公众号发送**文字**或**图片**，即可自动在孩子的中育云笔记下新建原生笔记（默认写入与 Android「家书」App 兼容的 `家书/爸爸` 或 `家书/妈妈` 目录，标题格式 `爸爸：...` / `妈妈：...`）。

## 功能特点

- **网页安全绑定**：发送「绑定」获取 10 分钟有效的一次性 H5 链接，避免在微信聊天记录中暴露密码；密码和 Token 使用 AES-256-GCM 加密保存在本地 SQLite。
- **个人订阅号 5 秒超时优化**：缓存 JWT，发送前按名称查找当前身份目录，并异步并发上传 9 个 OSS 资源对象；4 秒内完成直接被动回复成功，超出 4 秒先回复「正在写入」并在后台继续完成，同时按 `MsgId` 幂等去重，防止微信重试造成重复建笔记。
- **与 Android「家书」App 兼容**：默认保存至 `家书` 目录、使用 `爸爸：` / `妈妈：` 署名和相同画布尺寸（`1920×2184` PNG），并内置平板 1.13.6 版本号推进（`version 0 → 1`）。
- **支持文字与图片**：支持普通文本消息、微信图片消息，以及 `绑定` / `解绑` / `状态` / `目录 <名称>` / `署名 爸爸或妈妈` / `帮助` 指令。

## 本地运行

```bash
cd wechat_server
python -m venv .venv
# Windows PowerShell:
.venv\Scripts\Activate.ps1
# Linux / macOS:
# source .venv/bin/activate

pip install -r requirements.txt
cp .env.example .env
# 编辑 .env，填写 PUBLIC_BASE_URL、WECHAT_TOKEN、MASTER_KEY
uvicorn app.main:app --host 0.0.0.0 --port 8000
```

运行单元测试：

```bash
pytest -v
```

## Docker 部署

```bash
cd wechat_server
cp .env.example .env
# 编辑 .env，配置公网域名、WECHAT_TOKEN 和强随机 MASTER_KEY
docker compose up -d --build
```

建议在前面挂一层 Nginx / Caddy 反代到 `127.0.0.1:8000` 并开启 HTTPS（443 端口）。

## 微信公众平台配置

1. 登录 [微信公众平台](https://mp.weixin.qq.com/) → **设置与开发** → **基本配置** → **服务器配置**。
2. 填写：
   - **URL**：`https://你的域名/wechat`
   - **Token**：与 `.env` 中的 `WECHAT_TOKEN` 一致
   - **EncodingAESKey**：如选择「安全模式」或「兼容模式」，请将其与 `WECHAT_APP_ID` 一并填入 `.env`；若选择「明文模式」可留空。
3. 点击提交验证通过并启用即可。

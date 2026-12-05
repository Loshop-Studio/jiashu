# 在 iPhone 上使用家书

首版包含 uni-app 网页、iOS App 源码和独立的 FastAPI 服务。网页和服务部署在同一 HTTPS 域名下。仅使用网页时，不需要微信公众平台账号、DCloud 账号或 Apple 开发者账号。Android 仍直接连接中育。

## 家长和孩子怎么用

1. 用 iPhone 的 Safari 打开家里部署的家书网址，可以通过「分享 → 添加到主屏幕」创建图标。
2. 选择爸爸或妈妈，输入学校代码、孩子的中育账号和密码。只在信任的服务器上登录。学校网关仅返回 HTTP 时，确认风险后可单独允许学校这一段使用 HTTP。
3. 在首页写日常消息，或点已有话题进入子目录。每条文字最多 60 字。点「图片」，选图确认后发送。支持 JPEG、PNG、WebP，最大 10 MB。iPhone 原图若为 HEIC，请先导出为 JPEG。
4. 孩子打开中育云笔记并同步，进入「家书 / 爸爸」或「家书 / 妈妈」。给谁回信就在哪个目录或它的话题里新建笔记，写完保存并同步。
5. 家长点「刷新」。聊天界面在前台时每 3 分钟自动刷新。红星表示未读，点开气泡可看正文，左右滑动翻页，点击页面放大。话题有未读子消息时也会显示星号。

每个身份的目录在该身份首次使用时创建。路由按云笔记的父目录判断。共用学生账号的人可以切换身份，目录划分不提供独立的家长访问权限。旧版共用目录不自动搬迁，仍可在平板阅读。请让家长统一使用新版，旧客户端仍会读取整个家书目录。

网页保留学校、账号、身份、未读状态和临时登录凭证。服务端只在内存保留中育会话，密码只用于当次登录。登录最多保持 24 小时，中育会话过期、服务重启或退出后需要重新登录。关闭网页后没有后台推送。首版可进入已有话题，创建话题、编辑笔记和查看 PDF 请使用 Android。发送超时先刷新，当前页面内保持同一条消息重试会沿用消息编号。手机和浏览器分别保存已读状态。

## 部署服务

从部署包解压后在顶层目录执行。包内已有 `uniapp/dist/build/h5`。若使用源码仓库，先用 Node.js 22 在 `uniapp` 目录执行 `npm ci` 和 `npm run build:h5`，再回顶层目录。

### Python

使用 Python 3.11 或 3.12，建议在虚拟环境中运行。Linux 需要中文字体，如 Debian 的 `fonts-wqy-zenhei`。也可以设置 `FONT_PATH` 为中文字体绝对路径。

```sh
python -m pip install -r wechat_server/mobile-requirements.txt
python -m uvicorn app.mobile:app --app-dir wechat_server --host 127.0.0.1 --port 8000 --workers 1 --no-access-log --limit-concurrency 32
```

本机可在浏览器打开 `http://127.0.0.1:8000`。服务和网页无需配置数据库。不要启动多个进程，会话保存在单进程内存中。

### Docker

```sh
docker build -f mobile.Dockerfile -t jiashu-mobile .
docker run -d --name jiashu-mobile --restart unless-stopped -p 127.0.0.1:8000:8000 jiashu-mobile
```

### 让 iPhone 访问

让可信的 HTTPS 域名指向服务器，用反向代理将整个站点转发至 `127.0.0.1:8000`，不要把后端 HTTP 端口直接开放给公网。家庭使用可限制访问来源。服务器需能访问学校网关、学校服务及阿里云 OSS。手机也要能访问 OSS 才能查看正文。

使用 Caddy 时可把下面的示例域名替换成自己的域名。

```caddyfile
letters.example.com {
    reverse_proxy 127.0.0.1:8000
}
```

如使用 Nginx，建议设置 `client_max_body_size 11m`、`proxy_read_timeout 180s`。登录返回 401 时重新登录。目录重名、移动或被共享时，请先在平板整理并同步，再重试。

## 打包原生 iOS App

1. 在 `uniapp` 下创建 `.env.production.local`，写入 `VITE_JIASHU_URL=https://你的服务域名`，末尾不加斜杠。网页始终使用当前域名。
2. 用 HBuilderX 导入 `uniapp` 项目，在 `src/manifest.json` 配置自己的 DCloud AppID 和 iOS 应用标识。执行 `npm ci` 和 `npm run build:app` 可编译应用资源。
3. 使用 HBuilderX 的 iOS 打包功能和自己的 Apple 签名证书、描述文件生成可安装的 IPA。部署包内没有签名 IPA。若只用 Safari，可以跳过本节。

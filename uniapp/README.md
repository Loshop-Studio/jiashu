# 在 iPhone 上使用家书

首版包含 uni-app 网页、iOS App 源码和独立的 FastAPI 服务。网页和服务部署在同一 HTTPS 域名下。仅使用网页时，不需要微信公众平台账号、DCloud 账号或 Apple 开发者账号。Android 仍直接连接中育。

本页适用于家书网页端 0.1.2。

## 家长和孩子怎么用

<img src="../docs/images/iphone.png" width="680" alt="家书网页登录与收发消息示例，红星表示未读。">

1. 用 iPhone 的 Safari 打开家里部署的家书网址，可以通过「分享 → 添加到主屏幕」创建图标。
2. 选择爸爸或妈妈，输入学校代码、孩子的中育账号和密码。只在信任的服务器上登录。学校网关仅返回 HTTP 时，确认风险后可单独允许学校这一段使用 HTTP。
3. 在首页输入首条消息，点「新会话」创建笔记。继续聊天时点开已有笔记，点「回复」把文字或图片追加到末尾。每条文字最多 60 字。点「图片」，选图确认后发送。支持 JPEG、PNG、WebP，最大 10 MB。iPhone 原图若为 HEIC，请先导出为 JPEG。
4. 孩子打开中育云笔记并同步，进入「家书 / 爸爸」或「家书 / 妈妈」。打开对应的笔记，在末尾新建一页回信，写完保存并同步。
5. 家长点「刷新」。聊天界面在前台时每 3 分钟自动刷新。红星表示未读，点开气泡可看正文，左右滑动翻页，点击页面放大。进入笔记时默认显示最新一页。页面打开时会检查新页并在顶部提示。

每个身份的目录在该身份首次使用时创建。路由按云笔记的父目录判断。共用学生账号的人可以切换身份，目录划分不提供独立的家长访问权限。旧版共用目录不自动搬迁，仍可在平板阅读。请让家长统一使用新版，旧客户端仍会读取整个家书目录。

**误删文件夹后怎么办？** 在平板原位置按原名重建私有文件夹，例如 `家书 / 爸爸`，同步中育云笔记，再在家书点「同步」或「刷新」。同一层只保留一个同名目录。同名的新笔记会作为另一段会话。重建目录不会恢复已删除的笔记。

网页保留学校、账号、身份、未读状态和临时登录凭证。默认最多登录 24 小时，中育凭证提前失效时需重新登录。关闭网页后没有后台推送。旧话题目录继续保留，编辑笔记和查看 PDF 请使用 Android。发送超时先刷新，当前页面内保持同一条消息重试会沿用消息编号。手机和浏览器分别保存已读状态。

**在 iPhone 上减少重复登录**

在登录页开启「保持登录」，填写 1 至 90 天的整数（预填 30 天），再点「进入家书」。从本次登录开始计时，到期后重新输入密码。需要更改天数时，先退出再登录。网页会记住上次选的天数。

仅在可信设备和服务器上开启。开启后，家书服务器在内存中暂存密码，中育凭证过期时会尝试自动登录。家书不会把密码写入浏览器存储或服务器磁盘。主动退出、到期或服务重启会清除会话。学校要求验证或密码变化时需手动登录。

## 一键部署到 Linux

服务器需安装 Ubuntu 24.04 或 Debian 12、systemd、curl 和 iproute2，能访问 GitHub、系统软件源和 PyPI。用有 sudo 权限的账号登录服务器。可先[阅读脚本](../install.sh)，再按站点情况选择一条命令。命令固定到安装脚本的提交，下载家书 0.1.2 部署包并核对 SHA-256。

**已有 HTTPS 站点**，在服务器上运行下面的命令，再把家书域名的全部请求反向代理到 `127.0.0.1:8000`。

```bash
curl -fsSL https://raw.githubusercontent.com/nickfox395/jiashu/83393ed13c32a810f6a9a95131363891c5cb8636/install.sh | sudo bash
```

**需要自动配置 HTTPS**，先把域名解析到服务器，确认公网 TCP 80、443 可达且未占用。将下面的 `letters.example.com` 换成自己的域名，执行这一条即可。

```bash
curl -fsSL https://raw.githubusercontent.com/nickfox395/jiashu/83393ed13c32a810f6a9a95131363891c5cb8636/install.sh | sudo bash -s -- --domain letters.example.com
```

- 仅校验包时，将命令中竖线右侧替换为 `bash -s -- --check`。无需 sudo，不写入服务或系统配置。
- 本机 8000 已被占用时，在竖线右侧使用 `sudo bash -s -- --port 8090`。可同时加 `--domain 你的域名`。已有代理请将上游端口一并改为 8090。
- 个人仓库无法访问时，可把脚本地址里的 `nickfox395` 改为 `Loshop-Studio`。脚本下载 ZIP 失败也会尝试工作室镜像，校验值相同。

### 升级已有网页服务

已通过一键脚本安装或升级到 0.1.1 的用户，在原服务器上运行以下命令升级到 0.1.2。

```bash
curl -fsSL --retry 3 https://github.com/Loshop-Studio/jiashu/releases/download/v0.3.17/update-jiashu-pages.sh -o update-jiashu-pages.sh && sudo bash update-jiashu-pages.sh
```

如果仍在使用 0.1.0（包括应用过官方登录修复的版本），先用下面的命令升到 0.1.1，再执行上面的命令。

```bash
curl -fL --retry 3 https://github.com/Loshop-Studio/jiashu/releases/download/v0.3.16/update-jiashu-folders.sh -o update-jiashu-folders.sh && sudo bash update-jiashu-folders.sh
```

如果中育明确报告目录主键重复，家书会先回读并复用已有的私有目录。确认目标目录和原编号都不可见后，才会用固定备用编号重试一次。其他 9999 错误仍会提示。

脚本会核对程序和网页文件、备份旧版并重启家书网页服务。遇到手动修改过的文件时会停止。启动检查失败时会恢复旧文件。重启后请在网页重新登录。如果仍有报错，页面会显示具体步骤与原因。

### 脚本会安装什么

安装目录为 `/opt/jiashu-mobile`。脚本按需通过 APT 安装 Python 虚拟环境、中文字体和 CA 证书，再把 Python 依赖装到应用自己的虚拟环境。根目录和脚本不需要填写学校账号。服务由 systemd 以非特权身份运行，默认仅监听本机 8000，开机自启。

指定域名时，脚本从系统软件源提取 Caddy，启动独立的 `jiashu-https` 服务，不改动 Nginx、系统 Caddy 或防火墙。Ubuntu 的软件源需要包含 universe。证书存放在 `/var/lib/jiashu-https` 并由 Caddy 自动续期。独立提取的 Caddy 程序和虚拟环境中的依赖需要部署者维护更新。

相同配置再次运行会检查现有服务。目录、配置或服务名冲突时脚本停止。新服务启动失败会尝试清理这次创建的文件和服务，已安装的系统依赖和证书目录保留。

### 如何确认安装成功

脚本会检查首页和未登录的消息接口。看到「家书网页与 API 已就绪」后，在 iPhone 上用 Safari 打开自己的 HTTPS 网址。首次申请证书可能需要稍等，只有浏览器正常显示安全连接后再输入学生账号。

| 想检查什么 | 在服务器执行 |
| --- | --- |
| 服务状态 | `sudo systemctl status jiashu-mobile` |
| 网页或接口报错 | `sudo journalctl -u jiashu-mobile -n 50` |
| 重启应用，所有人需重新登录 | `sudo systemctl restart jiashu-mobile` |
| 自动 HTTPS 证书或连接报错 | `sudo journalctl -u jiashu-https -n 50` |
| 停止应用并取消自启 | `sudo systemctl disable --now jiashu-mobile`，使用自动 HTTPS 时也对 `jiashu-https` 执行同一操作 |

证书申请失败时，检查域名的 A 和 AAAA 记录是否都指向可访问的服务器，以及云防火墙是否放行 TCP 80 和 443。保持后端端口只监听本机。

## 手动部署服务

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

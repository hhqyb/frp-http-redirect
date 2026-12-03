# frp-http-redirect

给 [frp](https://github.com/fatedier/frp) 补上「明文 HTTP 强制跳转 HTTPS」的能力。

## 为什么需要它

frp 本身**没有任何重定向功能**。`pkg/config/v1/proxy_plugin.go` 里一共只有 10 个客户端插件：

```
http2https  http_proxy  https2http  https2https  http2http
socks5  static_file  unix_domain_socket  tls2raw  virtual_net
```

它们全是**转发器**，没有一个能返回 301。最容易被误用的 `http2https`，实现上是拿 `http.Transport{TLSClientConfig: {InsecureSkipVerify: true}}` 建一条到 `localAddr` 的 TLS 连接做反向代理，客户端看到的仍然是 HTTP，不会跳转。

同时，`type = "https"` 的代理只注册到 frps 的 SNI 路由表（`VhostHTTPSMuxer`），HTTP 路由表（`httpVhostRouter`）里没有它。所以只配了 https 代理时，80 端口的请求会得到 `ErrNoRouteFound` → 404。

结论：跳转必须由一个真正的 HTTP 服务端来做，frp 只负责把请求送到它面前。

## 工作原理

```
浏览器 http://app1.example.com
  → :80          frps 的 vhostHTTPPort，按 Host 命中 http 代理
  → frpc         转发到 127.0.0.1:8080
  → 本服务       返回 301 Location: https://app1.example.com/原路径?原参数
  → :443         仍走原有的 https 代理（SNI → https2http → 后端）
```

443 那条链路完全不受影响，不需要任何改动。

## 文件

| 文件 | 说明 |
|---|---|
| `redirect_server.py` | 跳转服务，纯标准库，只监听回环 |
| `install.sh` | 部署脚本，**只装服务，不改你的 frp 配置** |
| `frp-redirect.service` | systemd unit，开机自启 + 崩溃拉起 |
| `frpc-http-redirect.snippet.toml` | 需要你手动追加到 `frpc.toml` 的代理定义 |

## 前置条件

- Linux + systemd
- Python 3.6+
- frps 的 `frps.toml` 顶层已设置 `vhostHTTPPort = 80`

## 部署

```bash
git clone <this-repo> && cd frp-http-redirect

# 装跳转服务（默认装到 /opt/frp，用 FRP_DIR 覆盖）
sudo bash install.sh
# 自定义：sudo FRP_DIR=/usr/local/frp bash install.sh
```

脚本会装文件、写 unit、启动、自检，最后把需要你手动加的 frpc 配置打印出来。

### 手动加 frpc 配置

把 `frpc-http-redirect.snippet.toml` 的内容追加到 `frpc.toml` 末尾，改 `name` 和 `customDomains`：

```toml
[[proxies]]
name = "app1-http"
type = "http"
customDomains = ["app1.example.com"]
localIP = "127.0.0.1"
localPort = 8080
```

```bash
systemctl restart frpc
```

三个必须对的点：

1. `type = "http"`，**不是** `"https"`
2. 不要写 `[proxies.plugin]`，也不需要 `crtPath` / `keyPath`
3. `name` 全局唯一

## 验证

```bash
# 服务自身
curl -i -H 'Host: app1.example.com' http://127.0.0.1:8080/some/path
# 期望 301 + Location: https://app1.example.com/some/path

# 端到端
curl -I http://app1.example.com
```

浏览器测试请用无痕窗口，普通窗口可能被之前失败留下的缓存干扰。

## 卸载

```bash
sudo bash install.sh --remove
```

然后手动删掉 `frpc.toml` 里对应的代理。

## 可调项

通过 systemd unit 的 `Environment=` 或同名环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `REDIRECT_LISTEN` | `127.0.0.1:8080` | 监听地址 |
| `REDIRECT_STATUS` | `301` | 改用 `308` 可保留 POST 的方法和请求体 |
| `REDIRECT_HTTPS_PORT` | 空 | 非 443 时填写，如 `8443` |
| `REDIRECT_ALLOWED_HOSTS` | 空 | 逗号分隔白名单；留空放行任何合法域名 |

默认响应带 `Cache-Control: no-store`，避免调试期浏览器把 301 记死。稳定后可以删掉 `redirect_server.py` 里那一行，让浏览器长期缓存。

## 说明

- 只绑定 `127.0.0.1`，外部扫不到，无需开防火墙
- Host 头做了格式校验，非法时返回 421，不会变成开放重定向
- 无第三方依赖，单文件，几百行

## License

MIT

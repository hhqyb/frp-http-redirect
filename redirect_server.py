#!/usr/bin/env python3
"""极简 HTTP -> HTTPS 跳转服务。

背景：frp 本身没有任何「强制跳转」能力。它只有 10 个 client plugin
（http2https / http_proxy / https2http / https2https / http2http / socks5 /
static_file / unix_domain_socket / tls2raw / virtual_net），全部是转发器，
没有一个能吐出 301。其中 http2https 只建 TLS 连接做反向代理，客户端看到的
仍然是 HTTP，不会跳转。

所以思路是：让 frpc 用一个 type = "http" 的代理把明文请求转到本服务，
由本服务返回 301，把浏览器推到 443（仍由 frps 按 SNI 路由到原有 https 代理）。

只用 Python3 标准库，无第三方依赖。默认监听 127.0.0.1，不对外暴露。

环境变量（都可省略，用默认值）：
  REDIRECT_LISTEN        监听地址，默认 127.0.0.1:8080
  REDIRECT_STATUS        状态码，默认 301；若需保留 POST 方法和请求体改用 308
  REDIRECT_HTTPS_PORT    非标准 HTTPS 端口时填写，如 8443；标准 443 留空
  REDIRECT_ALLOWED_HOSTS 逗号分隔的白名单；留空表示放行任何合法域名

退出码：正常运行时为长驻进程，Ctrl-C / SIGTERM 后退出。
"""

import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTEN = os.environ.get("REDIRECT_LISTEN", "127.0.0.1:8080").strip()
STATUS = int(os.environ.get("REDIRECT_STATUS", "301"))
HTTPS_PORT = os.environ.get("REDIRECT_HTTPS_PORT", "").strip()
ALLOWED = {
    h.strip().lower()
    for h in os.environ.get("REDIRECT_ALLOWED_HOSTS", "").split(",")
    if h.strip()
}

# 只接受形如 a.b.c 的合法主机名，挡掉 Host 头注入导致的开放重定向
HOST_RE = re.compile(
    r"^(?=.{1,253}$)[a-z0-9]([a-z0-9-]*[a-z0-9])?"
    r"(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$"
)


def parse_listen(value):
    """把 127.0.0.1:8080 / [::1]:8080 / :8080 解析成 (host, port)。"""
    if value.startswith("["):
        host, _, port = value[1:].partition("]:")
        return host, int(port)
    host, _, port = value.rpartition(":")
    return (host or "127.0.0.1"), int(port)


class Handler(BaseHTTPRequestHandler):
    server_version = "frp-redirect"
    protocol_version = "HTTP/1.1"

    def version_string(self):
        # 不暴露 Python 版本号
        return self.server_version

    def _redirect(self):
        raw = (self.headers.get("Host") or "").strip()
        host = raw.split(":")[0].strip().lower().rstrip(".")

        if not host or not HOST_RE.match(host) or (ALLOWED and host not in ALLOWED):
            # Host 不合法时回 421 而不是跳走，避免开放重定向
            self.send_error(421, "Misdirected Request")
            return

        target_host = host if not HTTPS_PORT else "%s:%s" % (host, HTTPS_PORT)
        target = "https://%s%s" % (target_host, self.path)

        self.send_response(STATUS)
        self.send_header("Location", target)
        self.send_header("Content-Length", "0")
        # 调试期不让浏览器把 301 记死；稳定后删掉本行即可长期缓存
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    do_GET = _redirect
    do_HEAD = _redirect
    do_POST = _redirect
    do_PUT = _redirect
    do_PATCH = _redirect
    do_DELETE = _redirect
    do_OPTIONS = _redirect

    def log_message(self, fmt, *args):
        sys.stderr.write(
            "[%s] %s %s\n"
            % (self.log_date_time_string(), self.address_string(), fmt % args)
        )


def main():
    bind, port = parse_listen(LISTEN)
    httpd = ThreadingHTTPServer((bind, port), Handler)
    httpd.daemon_threads = True
    sys.stderr.write(
        "frp-redirect listening on %s:%d -> %d, allowed=%s\n"
        % (bind, port, STATUS, ",".join(sorted(ALLOWED)) or "*")
    )
    sys.stderr.flush()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()

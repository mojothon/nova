# 安全套件 (Security)

`nova.security` 提供认证、授权与加固原语。公开 API 均可通过 `from nova.security import ...` 导入。

## JWT

HS256 签名的 JWT 创建与校验，携带 email claim 用于用户身份验证：

```mojo
from nova.security import jwt_create, jwt_verify

var token = jwt_create(
    secret, user_id=1, role="admin", email="admin@example.com", expires_in=3600,
)
var claims = jwt_verify(secret, token)  # PythonObject dict；验签 + 过期校验
```

## 密码哈希

基于 mojo-bcrypt 原生 KDF 的密码哈希与验证（`$nova-bcrypt$` 格式），兼容遗留 `$2b$` 格式：

```mojo
from nova.security import hash_password, verify_password

var hashed = hash_password(plaintext)            # 生成哈希
var ok = verify_password(plaintext, hashed)      # 验证（原生 + 遗留格式）
```

## CSRF（Double-Submit Cookie）

```mojo
from nova.security import CsrfMiddleware

app.add_middleware(CsrfMiddleware())
```

`CsrfConfig` 用于配置；`csrf_set_cookie` 手动种 cookie。

## 安全响应头

Helmet 风格的安全响应头中间件：

```mojo
from nova.security import SecurityHeadersMiddleware

app.add_middleware(SecurityHeadersMiddleware())
```

`SecurityHeadersConfig` 用于配置（X-Content-Type-Options、CSP、HSTS 等）。

## 凭据脱敏（Redaction）

日志、trace dump、DEBUG 头摘要里可以出现"**有没有**带凭据"和"**多大**"，
但绝不能出现凭据本身。`nova.security.redact` 提供三层入口：

```mojo
from nova.security.redact import (
    is_sensitive_header, redact_value, redact_headers,
    redact_header_summary, redact_wire,
)

redact_value("Bearer abc")            # "[secret, 10 bytes]"
redact_headers(headers^)              # HeaderMap：Authorization/Cookie 等值被替换
redact_header_summary(req.headers)    # Dict 视图 → 单行 "Auth=[secret, N bytes]; Accept=…"
redact_wire(raw_bytes^)               # 原始字节：curl -v 那种粘贴件也能安全打印
```

- **识别**：`Authorization`、`Proxy-Authorization`、`Cookie`、`Set-Cookie`、`X-Api-Key`、
  `X-CSRF-Token` 等（大小写与空格不敏感），其余头原样放行——过度脱敏会掩盖真实 bug。
- **保留字节数**：`[secret, 32 bytes]` 仍告诉你"token 确实发出去了"，也能看出截断或换错，
  但没有泄露内容本身。`redact_wire` 按字节长度统计冒号后的全部内容
  （`Set-Cookie` 的 `Path=/; HttpOnly` 这类属性也算在内）。
- **宁可多脱**：`redact_wire` 会把 body 里"看起来像凭据头"的行一并遮掉
  （multipart part、内嵌的抓包文本）。多遮一行只是少一点信息，漏遮一行就是泄露凭据。
- **落地**：`LoggerMiddleware` 在 DEBUG 级别打印的 `HDR` 行走 `redact_header_summary`；
  `TransportClient(trace=True)` 的报文打印走 `redact_wire`。任何新的打头代码都应走这两个入口。

## 请求校验与 API 版本化

- **校验**：`nova.routing.validation.Schema.validate`，非法请求返回 422。
- **限流**：`nova.middlewares.RateLimitMiddleware`。
- **版本化**：`nova.routing.VersionedGroup` + Strategy。

## 测试

`pixi run test-jwt`、`pixi run test-security`、`pixi run test-validation`。

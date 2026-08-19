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

## 请求校验与 API 版本化

- **校验**：`nova.routing.validation.Schema.validate`，非法请求返回 422。
- **限流**：`nova.middlewares.RateLimitMiddleware`。
- **版本化**：`nova.routing.VersionedGroup` + Strategy。

## 测试

`pixi run test-jwt`、`pixi run test-security`、`pixi run test-validation`。

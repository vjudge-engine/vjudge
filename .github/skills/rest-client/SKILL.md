---
name: rest-client
description: "Use this skill whenever the user wants to write, debug, or improve HTTP requests using the REST Client VS Code extension (.http or .rest files). Triggers include: any mention of '.http file', 'rest client', 'vscode rest client', 'http file testing', or requests to build API test suites, chain requests, store tokens, set up environments, use variables in HTTP requests, or convert curl commands to .http format. Also use when the user asks how to capture response values (tokens, IDs) for use in later requests, set up dev/staging/prod environments for API testing, or test e-commerce, auth, or CRUD API flows. Use this skill even if the user just pastes a curl command and asks to 'test this in VS Code'."
---

# REST Client — VS Code Extension

## Overview

REST Client lets you write HTTP requests in plain `.http` or `.rest` files and send them directly from VS Code. The power is in **request chaining**: capturing tokens, IDs, and state from one response and injecting them into the next request automatically.

## Quick Reference

| Task | Pattern |
|------|---------|
| Send a request | Click `Send Request` CodeLens above the request line, or `Ctrl+Alt+R` |
| Separate requests in one file | `###` delimiter (3+ `#` chars on its own line) |
| Reference a variable | `{{variableName}}` |
| Capture response value | `# @name myReq` then `{{myReq.response.body.$.path}}` |
| Switch environment | `Ctrl+Alt+E` or click env name in status bar |
| Use OS secret | `{{$processEnv VAR_NAME}}` |
| Use .env file secret | `{{$dotenv VAR_NAME}}` |
| Generate a GUID | `{{$guid}}` |
| Current timestamp | `{{$timestamp}}` |
| ISO date | `{{$datetime iso8601}}` |
| Random integer | `{{$randomInt 1 100}}` |

---

## Variable Types — When to Use Each

| Type | Definition Location | Syntax | Scope |
|------|-------------------|--------|-------|
| **Environment** | `settings.json` | `{{varName}}` | All `.http` files in workspace |
| **File** | Top of `.http` file with `@name = value` | `{{varName}}` | Current file only |
| **Request** | `# @name reqName` before a request | `{{reqName.response.body.$.path}}` | Current file only |
| **Prompt** | `# @prompt varName Description` before request | `{{varName}}` | Single send — not stored |
| **System** | Built-in, no definition needed | `{{$guid}}`, `{{$timestamp}}`, etc. | Anywhere |

**Priority when names collide:** Request > File > Environment

---

## 1. Request Basics

```http
# Minimal GET — method defaults to GET if omitted
https://api.example.com/users

###

# Full format: method + URL + HTTP version
GET https://api.example.com/users/1 HTTP/1.1
Accept: application/json

###

# POST with JSON body — blank line required between headers and body
POST https://api.example.com/users HTTP/1.1
Content-Type: application/json

{
  "name": "Alice",
  "email": "alice@example.com"
}

###

# Multi-line query params — start continuation lines with ? or &
GET https://api.example.com/products HTTP/1.1
    ?category=electronics
    &inStock=true
    &limit=20
```

---

## 2. Environments

Define in `settings.json`. Use `$shared` for values that don't change per environment:

```json
"rest-client.environmentVariables": {
  "$shared": {
    "apiVersion": "v1",
    "timeout": "30"
  },
  "local": {
    "baseUrl": "http://localhost:3000",
    "token": "dev-token-abc"
  },
  "staging": {
    "baseUrl": "https://staging.api.example.com",
    "token": "{{$shared stagingToken}}"
  },
  "production": {
    "baseUrl": "https://api.example.com",
    "token": "{{$shared prodToken}}"
  }
}
```

Reference env variables in any `.http` file:

```http
GET {{baseUrl}}/api/{{apiVersion}}/users HTTP/1.1
Authorization: Bearer {{token}}
```

---

## 3. File Variables

Defined at the top of the file with `@`. Available to all requests in that file:

```http
@baseUrl     = {{baseUrl}}/api/v1
@contentType = application/json
@defaultUser = alice@example.com

###

GET {{baseUrl}}/users HTTP/1.1
Content-Type: {{contentType}}
```

File variables can reference other file variables, system variables, and request variables:

```http
@createdAt = {{$datetime iso8601}}
@requestId = {{$guid}}
@authToken = {{login.response.body.$.token}}
```

---

## 4. Request Variables — Chaining Requests

The most powerful feature. Name a request with `# @name`, then extract values from its response for use downstream.

### 4.1 Naming a Request

```http
# @name login
POST {{baseUrl}}/auth/login HTTP/1.1
Content-Type: application/json

{
  "email": "{{$dotenv USER_EMAIL}}",
  "password": "{{$processEnv USER_PASS}}"
}
```

### 4.2 Extracting Values

```http
# From response body (JSONPath)
@authToken    = {{login.response.body.$.data.token}}
@refreshToken = {{login.response.body.$.data.refreshToken}}
@userId       = {{login.response.body.$.data.user.id}}

# From response header
@authToken    = {{login.response.headers.Authorization}}
@setCookie    = {{login.response.headers.Set-Cookie}}

# From request body (for reference)
@sentEmail    = {{login.request.body.$.email}}

# Wildcard — full body as string
@rawBody      = {{login.response.body.*}}
```

### 4.3 JSONPath Cheat Sheet

| Pattern | Meaning |
|---------|---------|
| `$.token` | Top-level `token` field |
| `$.data.user.id` | Nested field |
| `$.results[0].id` | First item in array |
| `$.items[*].id` | All IDs in array |
| `$.users[?(@.role=='admin')].id` | Filtered item |

### 4.4 XPath (for XML responses)

```http
@firstReplyId = {{getComments.response.body.//reply[1]/@id}}
```

### 4.5 Full Chain Example

```http
@baseUrl = {{baseUrl}}/api/v1

###

# @name login
POST {{baseUrl}}/auth/login HTTP/1.1
Content-Type: application/json

{ "email": "user@example.com", "password": "{{$processEnv PASS}}" }

###

@token = {{login.response.body.$.token}}

# @name getCart
GET {{baseUrl}}/cart HTTP/1.1
Authorization: Bearer {{token}}

###

@cartId = {{getCart.response.body.$.cart.id}}

# @name checkout
POST {{baseUrl}}/orders HTTP/1.1
Authorization: Bearer {{token}}
Content-Type: application/json

{ "cartId": "{{cartId}}", "userId": "{{login.response.body.$.user.id}}" }
```

> **CRITICAL:** Send the `# @name` request first before any request that references its response. Variables are session-scoped — they reset on VS Code restart.

---

## 5. Prompt Variables

Ask for user input at send time. Useful for OTPs, coupon codes, or anything that changes each run:

```http
# @prompt username Your login email
# @prompt otp One-time password from your email

POST {{baseUrl}}/auth/verify HTTP/1.1
Content-Type: application/json

{
  "username": "{{username}}",
  "otp": "{{otp}}"
}
```

Prompt variables override all other variable types and are never stored.

---

## 6. Authentication Patterns

### Basic Auth

```http
# All three are equivalent:
GET https://api.example.com/secure HTTP/1.1
Authorization: Basic user:password

# or base64 encoded
Authorization: Basic dXNlcjpwYXNzd29yZA==

# or space-separated (extension auto-encodes)
Authorization: Basic user password
```

### Bearer Token

```http
GET {{baseUrl}}/protected HTTP/1.1
Authorization: Bearer {{authToken}}
```

### Digest Auth

```http
GET {{baseUrl}}/digest HTTP/1.1
Authorization: Digest username password
```

### AWS Signature v4

```http
GET https://s3.amazonaws.com/my-bucket HTTP/1.1
Authorization: AWS {{$processEnv AWS_ACCESS_KEY_ID}} {{$processEnv AWS_SECRET_KEY}} region:us-east-1 service:s3
```

---

## 7. Request Body Formats

### JSON

```http
POST {{baseUrl}}/items HTTP/1.1
Content-Type: application/json

{
  "name": "Widget",
  "price": 9.99,
  "createdAt": "{{$datetime iso8601}}",
  "requestId": "{{$guid}}"
}
```

### Form URL-Encoded

```http
POST {{baseUrl}}/login HTTP/1.1
Content-Type: application/x-www-form-urlencoded

username=alice
&password=secret
&remember=true
```

### Multipart Form Data

```http
POST {{baseUrl}}/upload HTTP/1.1
Content-Type: multipart/form-data; boundary=----Boundary

------Boundary
Content-Disposition: form-data; name="description"

My file upload
------Boundary
Content-Disposition: form-data; name="file"; filename="data.csv"
Content-Type: text/csv

< ./data.csv
------Boundary--
```

### File Body (external file)

```http
POST {{baseUrl}}/import HTTP/1.1
Content-Type: application/xml

< ./payload.xml
```

Add `@` to process variables inside the file:

```http
< @ ./template.json
```

Override encoding:

```http
<@latin1 ./legacy.xml
```

### GraphQL

```http
POST https://api.github.com/graphql HTTP/1.1
Content-Type: application/json
Authorization: Bearer {{$processEnv GITHUB_TOKEN}}
X-REQUEST-TYPE: GraphQL

query ($owner: String!, $repo: String!) {
  repository(owner: $owner, name: $repo) {
    stargazerCount
    forkCount
  }
}

{
  "owner": "microsoft",
  "repo": "vscode"
}
```

---

## 8. System Variables Reference

| Variable | Output | Example |
|----------|--------|---------|
| `{{$guid}}` | UUID v4 | `550e8400-e29b-41d4-a716-446655440000` |
| `{{$timestamp}}` | Unix timestamp (now) | `1711929600` |
| `{{$timestamp -3 h}}` | 3 hours ago | `1711918800` |
| `{{$timestamp 1 d}}` | Tomorrow | `1712016000` |
| `{{$datetime iso8601}}` | ISO 8601 (UTC) | `2026-03-20T10:00:00.000Z` |
| `{{$datetime rfc1123}}` | RFC 1123 (UTC) | `Fri, 20 Mar 2026 10:00:00 GMT` |
| `{{$datetime "YYYY-MM-DD"}}` | Custom format | `2026-03-20` |
| `{{$localDatetime iso8601}}` | ISO 8601 (local TZ) | `2026-03-20T15:30:00.000+05:30` |
| `{{$randomInt 1 100}}` | Random int [1, 100) | `47` |
| `{{$processEnv VAR}}` | OS env variable | value of `$VAR` |
| `{{$dotenv VAR}}` | `.env` file variable | value from `.env` |

**Offset units for `$timestamp` / `$datetime`:** `y` `M` `w` `d` `h` `m` `s` `ms`

---

## 9. Security — Secrets Management

**Never hardcode secrets in `.http` files.** Use one of:

```http
# Option 1: OS environment variable
Authorization: Bearer {{$processEnv API_SECRET}}

# Option 2: .env file (add .env to .gitignore!)
Authorization: Bearer {{$dotenv API_SECRET}}

# Option 3: Indirect lookup via env setting
# settings.json: "staging": { "secretKey": "STAGING_API_KEY" }
# .http file:
Authorization: Bearer {{$processEnv %secretKey}}
# The % prefix treats the env var value as the OS variable name to look up
```

**.gitignore additions:**

```
.env
*.http    # optional — if files contain any sensitive paths
```

---

## 10. Per-Request Settings

Add above the request URL (same line syntax as `# @name`):

```http
# @note This deletes production data — requires confirmation
# @no-redirect
# @no-cookie-jar
DELETE {{baseUrl}}/admin/reset HTTP/1.1
Authorization: Bearer {{adminToken}}
```

| Setting | Effect |
|---------|--------|
| `# @note <message>` | Shows confirmation dialog before sending |
| `# @no-redirect` | Do not follow 3xx redirects for this request |
| `# @no-cookie-jar` | Do not save cookies from this response |

---

## 11. Response Preview Settings

Control what is shown in the preview panel via `rest-client.previewOption`:

| Value | Shows |
|-------|-------|
| `full` (default) | Status + headers + body |
| `headers` | Status + headers only |
| `body` | Body only |
| `exchange` | Full request + full response |

---

## 12. Common Patterns & Gotchas

### Always name requests that produce shared data
```http
# @name createUser        ← required to reference response below
POST {{baseUrl}}/users HTTP/1.1
...

@newUserId = {{createUser.response.body.$.id}}   ← works only after sending above
```

### Blank line is required before body
```http
POST {{baseUrl}}/items HTTP/1.1
Content-Type: application/json
                                   ← this blank line is mandatory
{ "name": "Widget" }
```

### Variables in URL path vs query string
```http
# Path variable — embed directly
GET {{baseUrl}}/orders/{{orderId}} HTTP/1.1

# Query string — can be split across lines
GET {{baseUrl}}/orders HTTP/1.1
    ?status=pending
    &userId={{userId}}
```

### Re-send named requests after VS Code restart
Request variables are in-memory only. After restarting VS Code, re-send `# @name` requests (login, etc.) before running dependent requests.

### Hover to debug variable resolution
Hover over any `{{variableName}}` in the editor — VS Code shows the resolved value (or flags unresolved references in red).

### cURL import
Paste a curl command directly into a `.http` file and send it — REST Client parses it automatically. Or right-click → **Copy Request As cURL** to go the other direction.

---

## 13. Keyboard Shortcuts

| Action | Windows/Linux | macOS |
|--------|--------------|-------|
| Send Request | `Ctrl+Alt+R` | `Cmd+Alt+R` |
| Cancel Request | `Ctrl+Alt+K` | `Cmd+Alt+K` |
| Rerun Last Request | `Ctrl+Alt+L` | `Cmd+Alt+L` |
| Request History | `Ctrl+Alt+H` | `Cmd+Alt+H` |
| Switch Environment | `Ctrl+Alt+E` | `Cmd+Alt+E` |
| Generate Code Snippet | `Ctrl+Alt+C` | `Cmd+Alt+C` |
| Navigate Symbols | `Ctrl+Shift+O` | `Cmd+Shift+O` |

---

## Critical Rules

- **`# @name` must be on the line immediately before the request URL** — no blank lines between them
- **Blank line between headers and body is mandatory** — body starts after first blank line
- **Send named requests before referencing their responses** — variables are not pre-populated
- **`{{$processEnv VAR}}`** reads from the OS shell environment — set variables in `.bashrc` / `.zshrc` / PowerShell profile
- **`{{$dotenv VAR}}`** reads from a `.env` file in the same directory as the `.http` file
- **Request variables reset on restart** — keep login/seed requests at the top of each file for easy re-running
- **JSONPath starts with `$`** — `$.token` not `.token` or `token`
- **Header names in response references are case-insensitive** — `{{req.response.headers.content-type}}` works
- **`###` delimiter requires the `#` chars to start at column 1** — do not indent them

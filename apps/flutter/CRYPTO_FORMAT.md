# Pebble 字段加密格式规范（Dart 重写 P0 资产）

来源：`crates/pebble-crypto/src/aes.rs`、`crates/pebble-crypto/src/lib.rs`、`crates/pebble-crypto/src/storage.rs`（2026-12-05 逐行核对）。Dart 实现必须逐字节兼容本规范；下面的测试向量由独立 AES-GCM 实现生成并已回解验证，Dart 单元测试必须全过。

## 密钥

- DEK：32 字节，AES-256-GCM。
- macOS/iOS：钥匙串 service `com.pebble.email`、entry `master-dek`，值为 64 字符 hex。Dart 侧 macOS 必须读同一条目。
- Android：Keystore 保护后以 hex 注入（Rust 侧 `CryptoService::from_key_hex`）。

## 密文格式

两种格式，解密时按前缀区分：

1. **Legacy（无信封）**：`nonce(12) || ciphertext || tag(16)`，AES-256-GCM，AAD 为空。
2. **V1 信封**：`"PEBBLE\0\x01"(8) || nonce(12) || ciphertext || tag(16)`。
   - GCM 的 AAD = 信封头(8 字节) || context_aad。
   - context_aad = `"pebble.crypto.context.v1\0"` || u64be(len(purpose)) || purpose || u64be(len(record_id)) || record_id（长度为字节数，大端）。
   - 已知 purpose：`accounts.auth_data`、`secure_user_data.value`（见 storage.rs；其余用途以各调用点 `encrypt_for` 的实参为准，移植时逐个登记）。

## 解密规则（安全语义，不可弱化）

- 数据以 `PEBBLE\0` 开头即按信封处理：第 8 字节版本必须为 1，否则报错；**任何信封认证失败都是终局错误，禁止回退到 legacy 解密**（Rust 测试 `v1_envelope_authentication_failure_never_falls_back_to_legacy` 固化了此语义：legacy 密文的 nonce 恰好以信封头开头时，信封解密必须失败）。
- 非信封数据按 legacy 解密成功后标记 needs_migration；存储层读取时以 compare-and-swap 把该记录升级为 v1 信封（见 storage.rs 的 `decrypt_account_auth_data`）。
- 数据长度 < 12+16 直接报错。

## 测试向量

固定密钥 `000102...1f`（0..31），固定 nonce `a0a1a2a3a4a5a6a7a8a9aaab`。

### 向量 A（legacy）
- 明文：`hello pebble`
- 密文 hex：`a0a1a2a3a4a5a6a7a8a9aaab8e7d10412aeb72da0007ebb68c4f698d795e2c6b7d1d33d5d9e95409`

### 向量 B（v1 信封，purpose=`accounts.auth_data`，record=`account-1`）
- 明文：`{"password":"s3cret","refresh_token":"rt-123"}`
- 密文 hex：`504542424c450001a0a1a2a3a4a5a6a7a8a9aaab9d3a0c4c36b875d01001a5e92509f3bd02c92d32be953009fa7c43f517f4016eb91329dd9500214972ad36fb2b07724818462e5ce28ccf1946d17ea78a06`

### 向量 C（v1 信封，purpose=`secure_user_data.value`，record=`push-relay`）
- 明文：`你好，Pebble`（UTF-8 hex `e4bda0e5a5bdefbc8c506562626c65`）
- 密文 hex：`504542424c450001a0a1a2a3a4a5a6a7a8a9aaab02a5dcc8e076ed03ee35e2b16516a5f65d194ba0420c559479fe591d1b7bf3`

### 负例（必须失败）
- 向量 B 把 record 改为 `account-2` 解密 → 认证失败。
- 向量 B 第 8 字节改为 `0x02` → 报不支持的信封版本。
- 以向量 B 的密文走 legacy 路径（跳过信封判定）→ 不允许出现这种代码路径。

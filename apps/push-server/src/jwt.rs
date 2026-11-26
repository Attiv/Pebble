use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use pebble_core::now_timestamp;
use ring::rand::SystemRandom;
use ring::signature::{
    EcdsaKeyPair, RsaKeyPair, ECDSA_P256_SHA256_FIXED_SIGNING, RSA_PKCS1_SHA256,
};

/// Extracts the DER bytes from a PEM block (e.g. `PRIVATE KEY`).
pub fn decode_pem_pkcs8(pem: &str) -> Result<Vec<u8>, String> {
    let body: String = pem
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with("-----"))
        .collect();
    if body.is_empty() {
        return Err("PEM private key body is empty".to_string());
    }
    STANDARD
        .decode(body.as_bytes())
        .map_err(|e| format!("Invalid PEM base64 encoding: {e}"))
}

/// Signs an Apple APNs provider token JWT using ES256 (`.p8` PKCS#8 P-256 key).
pub fn sign_apns_es256_jwt(
    key_id: &str,
    team_id: &str,
    private_key_pem: &str,
    issued_at_secs: i64,
) -> Result<String, String> {
    let der = decode_pem_pkcs8(private_key_pem)?;
    let rng = SystemRandom::new();
    let key_pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &rng)
        .map_err(|e| format!("Invalid APNs ES256 PKCS#8 key: {e}"))?;

    let header = serde_json::json!({ "alg": "ES256", "kid": key_id });
    let claims = serde_json::json!({ "iss": team_id, "iat": issued_at_secs });
    let signing_input = format!(
        "{}.{}",
        URL_SAFE_NO_PAD.encode(header.to_string().as_bytes()),
        URL_SAFE_NO_PAD.encode(claims.to_string().as_bytes())
    );
    let sig = key_pair
        .sign(&rng, signing_input.as_bytes())
        .map_err(|_| "ES256 signing failed".to_string())?;
    Ok(format!(
        "{signing_input}.{}",
        URL_SAFE_NO_PAD.encode(sig.as_ref())
    ))
}

/// Signs a Google Service Account OAuth2 assertion JWT using RS256 for FCM HTTP v1.
pub fn sign_fcm_rs256_assertion(
    client_email: &str,
    token_uri: &str,
    private_key_pem: &str,
) -> Result<String, String> {
    let der = decode_pem_pkcs8(private_key_pem)?;
    let key_pair =
        RsaKeyPair::from_pkcs8(&der).map_err(|e| format!("Invalid FCM RSA PKCS#8 key: {e}"))?;
    let now = now_timestamp();
    let header = serde_json::json!({ "alg": "RS256", "typ": "JWT" });
    let claims = serde_json::json!({
        "iss": client_email,
        "scope": "https://www.googleapis.com/auth/firebase.messaging",
        "aud": token_uri,
        "iat": now,
        "exp": now + 3600,
    });
    let signing_input = format!(
        "{}.{}",
        URL_SAFE_NO_PAD.encode(header.to_string().as_bytes()),
        URL_SAFE_NO_PAD.encode(claims.to_string().as_bytes())
    );
    let rng = SystemRandom::new();
    let mut sig = vec![0u8; key_pair.public().modulus_len()];
    key_pair
        .sign(&RSA_PKCS1_SHA256, &rng, signing_input.as_bytes(), &mut sig)
        .map_err(|_| "RS256 signing failed".to_string())?;
    Ok(format!("{signing_input}.{}", URL_SAFE_NO_PAD.encode(&sig)))
}

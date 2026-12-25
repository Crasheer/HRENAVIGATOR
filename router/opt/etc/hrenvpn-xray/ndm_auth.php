<?php
// hrenvpn-xray: verify router web-panel credentials against NDMS /auth.
//
// Reads {"login":"...","password":"...","url":"http://192.168.1.1/auth"}
// from stdin and prints one JSON line. Exit codes:
//   0 = credentials accepted
//   1 = credentials rejected
//   2 = NDMS unavailable / unsupported response
//
// Preferred scheme is x-ndw4-interactive (Argon2id + SHA3-512 HMAC, 3 POSTs);
// x-ndw2-interactive is kept as a fallback. The password is never logged or
// written to disk.

error_reporting(0);
ini_set('display_errors', '0');
ini_set('log_errors', '0');

function hx_out($code, $reason = '')
{
    if ($code === 0) {
        echo "{\"ok\":true}\n";
    } else {
        echo json_encode(
            array('ok' => false, 'reason' => $reason),
            JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE
        ) . "\n";
    }
    exit($code);
}

function hx_http($url, $method, $body = null, $cookie = '')
{
    $respHeaders = array();
    $ch = curl_init($url);
    if ($ch === false) {
        return array(0, $respHeaders, '', -1);
    }

    $headers = array(
        'Accept: application/json, text/plain, */*',
        'Expect:',
    );
    if ($body !== null) {
        $headers[] = 'Content-Type: application/json';
    }
    if ($cookie !== '') {
        $headers[] = 'Cookie: ' . $cookie;
    }

    curl_setopt_array($ch, array(
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_HEADER => false,
        CURLOPT_FOLLOWLOCATION => false,
        CURLOPT_CONNECTTIMEOUT => 4,
        CURLOPT_TIMEOUT => 10,
        CURLOPT_NOSIGNAL => true,
        CURLOPT_HTTP_VERSION => CURL_HTTP_VERSION_1_1,
        CURLOPT_PROXY => '',
        CURLOPT_NOPROXY => '*',
        CURLOPT_HTTPHEADER => $headers,
        CURLOPT_CUSTOMREQUEST => $method,
        CURLOPT_HEADERFUNCTION => function ($ch, $line) use (&$respHeaders) {
            $len = strlen($line);
            $trimmed = trim($line);
            if ($trimmed !== '' && strpos($trimmed, ':') !== false) {
                list($name, $value) = explode(':', $trimmed, 2);
                $respHeaders[] = array(strtolower(trim($name)), trim($value));
            }
            return $len;
        },
    ));
    if ($body !== null) {
        curl_setopt($ch, CURLOPT_POSTFIELDS, $body);
    }

    $raw = curl_exec($ch);
    if ($raw === false) {
        $errno = curl_errno($ch);
        curl_close($ch);
        return array(0, $respHeaders, '', $errno);
    }
    $status = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);
    return array($status, $respHeaders, (string) $raw, 0);
}

function hx_header_values($headers, $name)
{
    $values = array();
    foreach ($headers as $pair) {
        if ($pair[0] === $name) {
            $values[] = $pair[1];
        }
    }
    return $values;
}

function hx_header_first($headers, $name)
{
    $values = hx_header_values($headers, $name);
    return count($values) ? $values[0] : '';
}

function hx_www_has($headers, $scheme)
{
    $all = strtolower(implode('; ', hx_header_values($headers, 'www-authenticate')));
    return strpos($all, strtolower($scheme)) !== false;
}

function hx_store_cookies($headers, &$jar)
{
    foreach (hx_header_values($headers, 'set-cookie') as $line) {
        $pair = trim(explode(';', $line, 2)[0]);
        $eq = strpos($pair, '=');
        if ($eq !== false) {
            $name = trim(substr($pair, 0, $eq));
            $value = trim(substr($pair, $eq + 1));
            if ($name !== '') {
                $jar[$name] = $value;
            }
        }
    }
}

function hx_cookie_header($jar)
{
    $pairs = array();
    foreach ($jar as $name => $value) {
        $pairs[] = $name . '=' . $value;
    }
    return implode('; ', $pairs);
}

function hx_json_body($payload)
{
    return json_encode($payload, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
}

function hx_ndw4_data($headers)
{
    $raw = trim(hx_header_first($headers, 'x-ndm-data'));
    if ($raw === '') {
        return null;
    }
    $decoded = base64_decode($raw, true);
    if ($decoded === false) {
        return null;
    }
    $data = json_decode($decoded, true);
    return is_array($data) ? $data : null;
}

function hx_ndw2_verify($url, $login, $pass, $headers, &$jar)
{
    $realm = hx_header_first($headers, 'x-ndm-realm');
    $challenge = hx_header_first($headers, 'x-ndm-challenge');
    if ($realm === '' || $challenge === '') {
        return 2;
    }
    $digest = md5($login . ':' . $realm . ':' . $pass);
    $key = hash('sha256', $challenge . $digest);
    $body = hx_json_body(array('login' => $login, 'password' => $key));
    list($status, $respHeaders, , $errno) = hx_http($url, 'POST', $body, hx_cookie_header($jar));
    if ($errno !== 0) {
        return 2;
    }
    if ($status === 200) {
        return 0;
    }
    return $status === 401 ? 1 : 2;
}

function hx_ndw4_verify($url, $login, $pass, &$jar)
{
    if (!function_exists('sodium_crypto_pwhash') ||
        !defined('SODIUM_CRYPTO_PWHASH_ALG_ARGON2ID13')) {
        return 2;
    }

    $clientNonce = base64_encode(random_bytes(16));
    $body = hx_json_body(array('login' => $login, 'nonce' => $clientNonce));
    list($status, $headers, , $errno) = hx_http($url, 'POST', $body, hx_cookie_header($jar));
    hx_store_cookies($headers, $jar);
    if ($errno !== 0) {
        return 2;
    }
    if ($status === 200) {
        return 0;
    }
    if ($status === 403) {
        return 1;
    }
    if ($status !== 401) {
        return 2;
    }

    $rawData = hx_header_first($headers, 'x-ndm-data');
    if ($rawData === '') {
        return 1;
    }
    $data = hx_ndw4_data($headers);
    if (!$data) {
        return 2;
    }
    if (!isset($data['salt'], $data['nonce'], $data['iter'], $data['memcost']) ||
        !is_string($data['salt']) || !is_string($data['nonce'])) {
        return 2;
    }
    $saltB64 = $data['salt'];
    // The server's nonce field is used verbatim in phases 2/3 (it embeds the
    // echoed client nonce and the server part, e.g. "<clientNonce>@<server>");
    // the NDW4 browser client does not split it.
    $serverNonce = $data['nonce'];
    $iter = (int) $data['iter'];
    $memcost = (int) $data['memcost'];
    $salt = base64_decode($saltB64, true);
    if ($salt === false || strlen($salt) !== 16 || $serverNonce === '' ||
        $iter < 1 || $iter > 64 || $memcost < 8 || $memcost > 65536) {
        return 2;
    }

    $salted = sodium_crypto_pwhash(
        64,
        $pass,
        $salt,
        $iter,
        $memcost * 1024,
        SODIUM_CRYPTO_PWHASH_ALG_ARGON2ID13
    );
    $clientKey = hash_hmac('sha3-512', 'NDW4 Interactive Client Key', $salted, true);
    $storedKey = hash('sha3-512', $clientKey, true);
    $serverKey = hash_hmac('sha3-512', 'NDW4 Interactive Server Key', $salted, true);

    $authMessage = 'login1=' . $login . ',nonce1=' . $clientNonce
        . ';iter2=' . $iter . ',memcost2=' . $memcost
        . ',nonce2=' . $serverNonce . ',salt2=' . $saltB64
        . ';login3=' . $login . ',nonce3=' . $serverNonce;

    $clientSignature = hash_hmac('sha3-512', $authMessage, $storedKey, true);
    $clientProof = $clientKey ^ $clientSignature;
    $body = hx_json_body(array(
        'login' => $login,
        'nonce' => $serverNonce,
        'proof' => base64_encode($clientProof),
    ));
    list($status, $headers, , $errno) = hx_http($url, 'POST', $body, hx_cookie_header($jar));
    hx_store_cookies($headers, $jar);
    if ($errno !== 0) {
        return 2;
    }
    if ($status === 200) {
        return 0;
    }
    if ($status === 403) {
        return 1;
    }
    if ($status !== 401) {
        return 2;
    }

    $rawData = hx_header_first($headers, 'x-ndm-data');
    if ($rawData === '') {
        return 1;
    }
    $data = hx_ndw4_data($headers);
    if (!$data) {
        return 2;
    }
    if (!isset($data['signature']) || !is_string($data['signature'])) {
        return 1;
    }
    $serverSigB64 = $data['signature'];
    $serverSig = base64_decode($serverSigB64, true);
    $expectedSig = hash_hmac('sha3-512', $authMessage, $serverKey, true);
    if ($serverSig === false || !hash_equals($expectedSig, $serverSig)) {
        return 1;
    }

    $authMessage4 = $authMessage . ';signature4=' . $serverSigB64;
    $clientSignature2 = hash_hmac('sha3-512', $authMessage4, $storedKey, true);
    $signatureProof = $clientKey ^ $clientSignature2;
    $body = hx_json_body(array(
        'login' => $login,
        'nonce' => $serverNonce,
        'signature-proof' => base64_encode($signatureProof),
    ));
    list($status, , , $errno) = hx_http($url, 'POST', $body, hx_cookie_header($jar));
    if ($errno !== 0) {
        return 2;
    }
    if ($status === 200) {
        return 0;
    }
    return ($status === 401 || $status === 403) ? 1 : 2;
}

try {
    $rawInput = file_get_contents('php://stdin');
    $req = json_decode((string) $rawInput, true);
    if (!is_array($req)) {
        hx_out(2, 'unavailable');
    }
    $login = isset($req['login']) && is_string($req['login']) ? $req['login'] : '';
    $pass = isset($req['password']) && is_string($req['password']) ? $req['password'] : '';
    $url = isset($req['url']) && is_string($req['url']) && $req['url'] !== ''
        ? $req['url'] : 'http://192.168.1.1/auth';
    if ($login === '' || $pass === '' || strlen($login) > 128 || strlen($pass) > 256) {
        hx_out(1, 'rejected');
    }

    list($status, $headers, , $errno) = hx_http($url, 'GET');
    if ($errno !== 0) {
        hx_out(2, 'unavailable');
    }
    $jar = array();
    hx_store_cookies($headers, $jar);
    if ($status === 200) {
        hx_out(0);
    }
    if ($status !== 401) {
        hx_out(2, 'unavailable');
    }

    if (hx_www_has($headers, 'x-ndw4-interactive')) {
        $rc = hx_ndw4_verify($url, $login, $pass, $jar);
    } elseif (hx_www_has($headers, 'x-ndw2-interactive')) {
        $rc = hx_ndw2_verify($url, $login, $pass, $headers, $jar);
    } else {
        $rc = 2;
    }
    if ($rc === 0) {
        hx_out(0);
    }
    hx_out($rc === 1 ? 1 : 2, $rc === 1 ? 'rejected' : 'unavailable');
} catch (Throwable $e) {
    hx_out(2, 'unavailable');
}

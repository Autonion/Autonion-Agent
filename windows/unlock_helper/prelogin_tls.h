#pragma once

// Native Windows TLS. The private key belongs to the service account and never
// crosses the local pipe. Only the public certificate is stored beside the flows.
#define SECURITY_WIN32
#include <security.h>
#define SCHANNEL_USE_BLACKLISTS
#include <winternl.h>
#include <schannel.h>
#include <filesystem>
#include <fstream>
#include <ncrypt.h>
#include <memory>
#include <string>
#include <vector>

namespace prelogin {
using Cert = std::unique_ptr<const CERT_CONTEXT, decltype(&CertFreeCertificateContext)>;

inline std::string Fingerprint(PCCERT_CONTEXT cert) {
  BYTE hash[32]{};
  DWORD count = sizeof(hash);
  if (!cert || !CryptHashCertificate2(BCRYPT_SHA256_ALGORITHM, 0, nullptr,
      cert->pbCertEncoded, cert->cbCertEncoded, hash, &count) || count != sizeof(hash)) return {};
  static const char digits[] = "0123456789abcdef";
  std::string result;
  for (BYTE b : hash) {
    result += digits[b >> 4];
    result += digits[b & 15];
  }
  return result;
}

struct ServiceKey {
  NCRYPT_PROV_HANDLE provider = 0;
  NCRYPT_KEY_HANDLE key = 0;
  ~ServiceKey() {
    if (key) NCryptFreeObject(key);
    if (provider) NCryptFreeObject(provider);
  }
  bool Open(const wchar_t* name) {
    if (NCryptOpenStorageProvider(&provider, MS_KEY_STORAGE_PROVIDER, 0)) return false;
    if (!NCryptOpenKey(provider, &key, name, 0, NCRYPT_SILENT_FLAG)) return true;
    DWORD bits = 3072;
    return !NCryptCreatePersistedKey(provider, &key, NCRYPT_RSA_ALGORITHM, name, 0, 0) &&
           !NCryptSetProperty(key, NCRYPT_LENGTH_PROPERTY, reinterpret_cast<BYTE*>(&bits), sizeof(bits), 0) &&
           !NCryptFinalizeKey(key, 0);
  }
};

inline PCCERT_CONTEXT Issue(NCRYPT_KEY_HANDLE key, CRYPT_KEY_PROV_INFO* provider) {
  BYTE name[256]{};
  CERT_NAME_BLOB subject{sizeof(name), name};
  if (!CertStrToNameW(X509_ASN_ENCODING, L"CN=Autonion Prelogin", CERT_X500_NAME_STR,
                      nullptr, name, &subject.cbData, nullptr)) return nullptr;
  CERT_ALT_NAME_ENTRY entry{};
  entry.dwAltNameChoice = CERT_ALT_NAME_DNS_NAME;
  wchar_t hostname[] = L"*.autonion.invalid";
  entry.pwszDNSName = hostname;
  CERT_ALT_NAME_INFO san{1, &entry};
  BYTE encoded[256]{};
  CERT_EXTENSION extension{const_cast<char*>(szOID_SUBJECT_ALT_NAME2), FALSE, {sizeof(encoded), encoded}};
  if (!CryptEncodeObject(X509_ASN_ENCODING, X509_ALTERNATE_NAME, &san, encoded,
                         &extension.Value.cbData)) return nullptr;
  CERT_EXTENSIONS extensions{1, &extension};
  CRYPT_ALGORITHM_IDENTIFIER signature{};
  signature.pszObjId = const_cast<char*>(szOID_RSA_SHA256RSA);
  SYSTEMTIME expiry{};
  GetSystemTime(&expiry);
  expiry.wYear += 10;
  if (expiry.wMonth == 2 && expiry.wDay == 29) expiry.wDay = 28;
  return CertCreateSelfSignCertificate(key, &subject, 0, provider, &signature,
                                      nullptr, &expiry, &extensions);
}

inline bool MatchesKey(PCCERT_CONTEXT cert, CRYPT_KEY_PROV_INFO* info) {
  if (!cert || CertVerifyTimeValidity(nullptr, cert->pCertInfo) ||
      !CertSetCertificateContextProperty(cert, CERT_KEY_PROV_INFO_PROP_ID, 0, info)) return false;
  HCRYPTPROV_OR_NCRYPT_KEY_HANDLE handle{};
  DWORD spec{};
  BOOL release{};
  if (!CryptAcquireCertificatePrivateKey(cert, CRYPT_ACQUIRE_ONLY_NCRYPT_KEY_FLAG |
        CRYPT_ACQUIRE_CACHE_FLAG | CRYPT_ACQUIRE_COMPARE_KEY_FLAG | CRYPT_ACQUIRE_SILENT_FLAG,
        nullptr, &handle, &spec, &release)) return false;
  if (release) NCryptFreeObject(handle);
  return true;
}

class Identity {
 public:
  bool Load(std::wstring name, const std::wstring& file) {
    pin_.clear();
    cert_.reset();
    ServiceKey service;
    if (!service.Open(name.c_str())) return false;
    CRYPT_KEY_PROV_INFO info{};
    info.pwszContainerName = name.data();
    info.pwszProvName = const_cast<wchar_t*>(MS_KEY_STORAGE_PROVIDER);
    info.dwKeySpec = 0;  // CNG key storage provider
    std::ifstream input(std::filesystem::path(file), std::ios::binary | std::ios::ate);
    const auto length = input.tellg();
    if (length > 0 && length < 16384) {
      std::vector<BYTE> der(static_cast<size_t>(length));
      if (input.seekg(0).read(reinterpret_cast<char*>(der.data()), static_cast<std::streamsize>(der.size()))) {
        cert_.reset(CertCreateCertificateContext(X509_ASN_ENCODING, der.data(), static_cast<DWORD>(der.size())));
      }
    }
    input.close();
    if (!MatchesKey(cert_.get(), &info)) {
      cert_.reset(Issue(service.key, &info));
      if (!MatchesKey(cert_.get(), &info)) return false;
      const auto tmp = file + L".new";
      std::ofstream out(std::filesystem::path(tmp), std::ios::binary | std::ios::trunc);
      out.write(reinterpret_cast<const char*>(cert_->pbCertEncoded), cert_->cbCertEncoded);
      out.close();
      if (!out || !MoveFileExW(tmp.c_str(), file.c_str(),
                               MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) return false;
    }
    pin_ = Fingerprint(cert_.get());
    return !pin_.empty();
  }
  const std::string& pin() const { return pin_; }
  PCCERT_CONTEXT cert() const { return cert_.get(); }
 private:
  Cert cert_{nullptr, CertFreeCertificateContext};
  std::string pin_;
};

// One stream per worker. Retain extra encrypted records across handshake/read
// calls and unread plaintext across WebSocket header/payload boundaries.
class Stream {
 public:
  explicit Stream(SOCKET socket) : socket_(socket) {
    SecInvalidateHandle(&credential_);
    SecInvalidateHandle(&context_);
  }
  Stream(const Stream&) = delete;
  Stream& operator=(const Stream&) = delete;
  ~Stream() {
    if (SecIsValidHandle(&context_)) DeleteSecurityContext(&context_);
    if (SecIsValidHandle(&credential_)) FreeCredentialsHandle(&credential_);
  }

  bool Accept(const Identity& identity) {
    auto cert = identity.cert();
    if (identity.pin().empty() || !cert) return false;
    TLS_PARAMETERS params{};
    params.grbitDisabledProtocols = SP_PROT_SSL2_SERVER | SP_PROT_SSL3_SERVER |
                                  SP_PROT_TLS1_SERVER | SP_PROT_TLS1_1_SERVER;
    SCH_CREDENTIALS settings{};
    settings.dwVersion = SCH_CREDENTIALS_VERSION;
    settings.cCreds = 1;
    settings.paCred = &cert;
    settings.dwFlags = SCH_USE_STRONG_CRYPTO;
    settings.cTlsParameters = 1;
    settings.pTlsParameters = &params;
    if (AcquireCredentialsHandleW(nullptr, const_cast<wchar_t*>(UNISP_NAME_W),
        SECPKG_CRED_INBOUND, nullptr, &settings, nullptr, nullptr, &credential_, nullptr) != SEC_E_OK) return false;
    const auto start = GetTickCount64();
    bool more = true;
    while (GetTickCount64() - start < 10000) {
      if ((more || encrypted_.empty()) && !Receive()) return false;
      SecBuffer in[2]{{static_cast<ULONG>(encrypted_.size()), SECBUFFER_TOKEN, encrypted_.data()}, {}};
      SecBufferDesc input{SECBUFFER_VERSION, 2, in};
      SecBuffer out{0, SECBUFFER_TOKEN, nullptr};
      SecBufferDesc output{SECBUFFER_VERSION, 1, &out};
      ULONG attrs = 0;
      const auto status = AcceptSecurityContext(&credential_, SecIsValidHandle(&context_) ? &context_ : nullptr,
          &input, ASC_REQ_ALLOCATE_MEMORY | ASC_REQ_CONFIDENTIALITY | ASC_REQ_STREAM |
          ASC_REQ_REPLAY_DETECT | ASC_REQ_SEQUENCE_DETECT, SECURITY_NATIVE_DREP,
          &context_, &output, &attrs, nullptr);
      const bool sent = !out.cbBuffer || SendRaw(out.pvBuffer, out.cbBuffer);
      if (out.pvBuffer) FreeContextBuffer(out.pvBuffer);
      if (!sent) return false;
      more = status == SEC_E_INCOMPLETE_MESSAGE;
      if (more) continue;
      if (status != SEC_E_OK && status != SEC_I_CONTINUE_NEEDED) return false;
      KeepExtra(in[1]);
      if (status == SEC_E_OK) return (attrs & ASC_RET_CONFIDENTIALITY) &&
          QueryContextAttributesW(&context_, SECPKG_ATTR_STREAM_SIZES, &sizes_) == SEC_E_OK;
    }
    return false;
  }

  int Write(const char* data, int length) {
    const ULONG n = std::min(static_cast<ULONG>(length), sizes_.cbMaximumMessage);
    if (!n) return -1;
    std::vector<BYTE> record(sizes_.cbHeader + n + sizes_.cbTrailer);
    auto* body = record.data() + sizes_.cbHeader;
    memcpy(body, data, n);
    SecBuffer buffers[4]{{sizes_.cbHeader, SECBUFFER_STREAM_HEADER, record.data()},
                         {n, SECBUFFER_DATA, body}, {sizes_.cbTrailer, SECBUFFER_STREAM_TRAILER, body + n}, {}};
    SecBufferDesc desc{SECBUFFER_VERSION, 4, buffers};
    if (EncryptMessage(&context_, 0, &desc, 0) != SEC_E_OK) return -1;
    for (int i = 0; i < 3; ++i)
      if (!SendRaw(buffers[i].pvBuffer, buffers[i].cbBuffer)) return -1;
    return static_cast<int>(n);
  }

  int Read(char* data, int length) {
    while (offset_ == plain_.size()) {
      if (encrypted_.empty() && !Receive()) return -1;
      SecBuffer buffers[4]{{static_cast<ULONG>(encrypted_.size()), SECBUFFER_DATA, encrypted_.data()}, {}, {}, {}};
      SecBufferDesc desc{SECBUFFER_VERSION, 4, buffers};
      const auto status = DecryptMessage(&context_, &desc, 0, nullptr);
      if (status == SEC_E_INCOMPLETE_MESSAGE) {
        if (!Receive()) return -1;
        continue;
      }
      if (status != SEC_E_OK) return 0;
      SecBuffer extra{};
      for (auto& b : buffers) {
        if (b.BufferType == SECBUFFER_DATA && b.cbBuffer) {
          auto* p = static_cast<BYTE*>(b.pvBuffer);
          plain_.assign(p, p + b.cbBuffer);
          offset_ = 0;
        } else if (b.BufferType == SECBUFFER_EXTRA) extra = b;
      }
      KeepExtra(extra);
    }
    const auto n = std::min(plain_.size() - offset_, static_cast<size_t>(length));
    memcpy(data, plain_.data() + offset_, n);
    offset_ += n;
    return static_cast<int>(n);
  }

 private:
  bool SendRaw(const void* data, ULONG length) {
    auto* p = static_cast<const char*>(data);
    while (length) {
      const auto n = send(socket_, p, static_cast<int>(length), 0);
      if (n <= 0) return false;
      p += n;
      length -= n;
    }
    return true;
  }
  bool Receive() {
    if (encrypted_.size() >= 65536) {
      WSASetLastError(WSAEMSGSIZE);
      return false;
    }
    BYTE data[16384];
    const int n = recv(socket_, reinterpret_cast<char*>(data), sizeof(data), 0);
    if (n <= 0) {
      if (!n) WSASetLastError(WSAECONNRESET);
      return false;
    }
    encrypted_.insert(encrypted_.end(), data, data + n);
    return true;
  }
  void KeepExtra(const SecBuffer& extra) {
    const auto keep = extra.BufferType == SECBUFFER_EXTRA ? extra.cbBuffer : 0;
    encrypted_.erase(encrypted_.begin(), encrypted_.end() - keep);
  }
  SOCKET socket_;
  CredHandle credential_{};
  CtxtHandle context_{};
  SecPkgContext_StreamSizes sizes_{};
  std::vector<BYTE> encrypted_, plain_;
  size_t offset_ = 0;
};
}  // namespace prelogin

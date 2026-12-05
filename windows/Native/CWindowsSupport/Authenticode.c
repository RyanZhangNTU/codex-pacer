#include "CWindowsSupport.h"
#include <windows.h>
#include <wincrypt.h>
#include <wintrust.h>
#include <softpub.h>

#pragma comment(lib, "wintrust")
#pragma comment(lib, "crypt32")

int pacer_signed_by(const uint16_t *path, const uint16_t *publisher) {
    if (!path || !publisher) return 0;
    HANDLE image = CreateFileW((LPCWSTR)path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                               FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (image == INVALID_HANDLE_VALUE) return 0;
    WINTRUST_FILE_INFO file = {0};
    file.cbStruct = sizeof(file);
    file.pcwszFilePath = (LPCWSTR)path;
    file.hFile = image;
    WINTRUST_DATA data = {0};
    data.cbStruct = sizeof(data);
    data.dwUIChoice = WTD_UI_NONE;
    data.dwUnionChoice = WTD_CHOICE_FILE;
    data.pFile = &file;
    data.dwStateAction = WTD_STATEACTION_VERIFY;
    data.dwProvFlags = WTD_CACHE_ONLY_URL_RETRIEVAL | WTD_REVOCATION_CHECK_NONE;
    GUID policy = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    int valid = 0;
    if (WinVerifyTrust(INVALID_HANDLE_VALUE, &policy, &data) == ERROR_SUCCESS) {
        CRYPT_PROVIDER_DATA *provider = WTHelperProvDataFromStateData(data.hWVTStateData);
        CRYPT_PROVIDER_SGNR *signer = provider ? WTHelperGetProvSignerFromChain(provider, 0, FALSE, 0) : NULL;
        CRYPT_PROVIDER_CERT *leaf = signer ? WTHelperGetProvCertFromChain(signer, 0) : NULL;
        if (leaf && leaf->pCert) {
            WCHAR name[256];
            DWORD size = CertGetNameStringW(leaf->pCert, CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, NULL, NULL, 0);
            valid = size > 1 && size <= ARRAYSIZE(name) &&
                CertGetNameStringW(leaf->pCert, CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, NULL, name, size) == size &&
                wcscmp(name, (LPCWSTR)publisher) == 0;
        }
    }
    if (data.hWVTStateData) {
        data.dwStateAction = WTD_STATEACTION_CLOSE;
        WinVerifyTrust(INVALID_HANDLE_VALUE, &policy, &data);
    }
    CloseHandle(image);
    return valid;
}

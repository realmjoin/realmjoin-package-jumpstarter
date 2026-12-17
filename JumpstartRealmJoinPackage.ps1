Param(
    [string] $vendorName,
    [string] $applicationName,
    [switch] $isMacOsPackage,
    [string] $repositoryName,
    [string] $repositoryPath,
    [string] $repositoryNamespace,
    [string] $gitlabPersonalAccessToken = $Env:GitLabToken,
    [switch] $forceBrowserLogin,
    [switch] $doNotUseBrowserLogin,
    [switch] $gitUseSsh,
    [switch] $doNotQueryParameters,
    [switch] $doNotCreateRepository,
    [switch] $doNotCloneRepository,
    [switch] $doNotCopyTemplate,
    [switch] $doNotRunTemplateScript,
    [switch] $debugUseLocalTemplates,
    [Parameter(ValueFromRemainingArguments = $true)] $remainingArgumentsToPassToTemplate

)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version 2
Write-Host

$gitLabBaseUri = "https://gitlab.realmjoin.com"
# public OAuth application "RealmJoin GitLab Package Jumpstarter" (no client secret, PKCE only)
# its tokens are limited to the fine-grained permissions create_project and read_group
$gitLabOAuthApplicationId = "c403b60b5f66418bda198e7b6beb98f376aeed04db6ca567cf073a95d6bcc3fa"


# Signs the user in to GitLab using the default browser (OAuth authorization code flow with PKCE)
# and returns an access token for the GitLab API.
function Request-GitLabOAuthAccessToken {
    param([int] $timeoutSeconds = 180)

    $codeVerifier = New-UrlSafeRandomString
    $state = New-UrlSafeRandomString
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    $codeChallenge = ConvertTo-Base64Url $sha256.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($codeVerifier))

    # port 0 lets the OS pick a free port, GitLab ignores the port of loopback redirect URIs
    $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
        $redirectUri = "http://127.0.0.1:$($listener.LocalEndpoint.Port)/"
        $authorizeUri = "$gitLabBaseUri/oauth/authorize?response_type=code&scope=granular" +
            "&client_id=$gitLabOAuthApplicationId&redirect_uri=$([System.Uri]::EscapeDataString($redirectUri))" +
            "&state=$state&code_challenge=$codeChallenge&code_challenge_method=S256"

        Write-Host "Opening browser to sign in to GitLab (waiting up to $timeoutSeconds seconds)."
        Write-Host "If no browser opens, please navigate to:"
        Write-Host $authorizeUri
        Write-Host
        Start-Process $authorizeUri

        $callbackParameters = Wait-GitLabOAuthCallback -listener $listener -expectedState $state -timeoutSeconds $timeoutSeconds
    }
    finally {
        $listener.Stop()
    }

    if (-not $callbackParameters.ContainsKey("code")) {
        throw "GitLab sign-in failed: $($callbackParameters["error"]) $($callbackParameters["error_description"])"
    }

    $tokenRequest = @{
        grant_type    = "authorization_code"
        client_id     = $gitLabOAuthApplicationId
        code          = $callbackParameters["code"]
        code_verifier = $codeVerifier
        redirect_uri  = $redirectUri
    }
    return (Invoke-RestMethod "$gitLabBaseUri/oauth/token" -Method POST -Body $tokenRequest).access_token
}

# Answers HTTP requests on the loopback listener until one carries the OAuth result for our state
# and returns the query parameters of that request.
function Wait-GitLabOAuthCallback {
    param(
        [System.Net.Sockets.TcpListener] $listener,
        [string] $expectedState,
        [int] $timeoutSeconds
    )

    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (-not $listener.Pending()) {
            Start-Sleep -Milliseconds 200
            continue
        }

        $client = $listener.AcceptTcpClient()
        try {
            # browsers also open connections without sending anything, do not wait for those
            $client.ReceiveTimeout = 2000
            $stream = $client.GetStream()
            $reader = New-Object System.IO.StreamReader ($stream, [System.Text.Encoding]::ASCII)
            $requestLine = $reader.ReadLine()
            do { $headerLine = $reader.ReadLine() } while ($headerLine)

            $queryParameters = ConvertFrom-HttpRequestLine $requestLine
            $isOAuthResult = ($queryParameters["state"] -ceq $expectedState) -and
                ($queryParameters.ContainsKey("code") -or $queryParameters.ContainsKey("error"))

            if (-not $isOAuthResult) {
                Send-HttpResponse $stream "404 Not Found" "Not found."
            }
            elseif ($queryParameters.ContainsKey("code")) {
                Send-HttpResponse $stream "200 OK" "GitLab sign-in completed. You can close this tab and return to PowerShell."
                return $queryParameters
            }
            else {
                Send-HttpResponse $stream "200 OK" "GitLab sign-in failed. Please return to PowerShell for details."
                return $queryParameters
            }
        }
        catch [System.IO.IOException] {
            Write-Debug "Ignoring unusable connection on OAuth callback listener: $($_.Exception.Message)"
        }
        finally {
            $client.Close()
        }
    }

    throw "Timed out waiting for the GitLab sign-in in the browser."
}

# Returns the decoded query parameters of an HTTP GET request line (empty if there are none).
function ConvertFrom-HttpRequestLine {
    param([string] $requestLine)

    $queryParameters = @{}
    if ($requestLine -match '^GET\s+/\?(\S+)\s') {
        foreach ($pair in $Matches[1].Split('&')) {
            $name, $value = $pair.Split('=', 2)
            $queryParameters[$name] = [System.Uri]::UnescapeDataString(("$value" -replace '\+', ' '))
        }
    }
    return $queryParameters
}

function Send-HttpResponse {
    param([System.IO.Stream] $stream, [string] $status, [string] $message)

    $title = "RealmJoin GitLab Package Jumpstarter"
    $html = @(
        '<!DOCTYPE html>'
        '<html lang="en">'
        '<head>'
        '<meta charset="utf-8">'
        "<title>$title</title>"
        '<style>'
        'body { margin: 0; background: #f3f4f6; color: #1f2328; font: 1.25rem/1.5 "Segoe UI", system-ui, sans-serif; }'
        'main { max-width: 34rem; margin: 15vh auto 0; padding: 2rem 2.5rem; background: #fff; border-radius: 8px;'
        '       box-shadow: 0 1px 4px rgba(0, 0, 0, 0.2); }'
        'h1 { margin: 0 0 1rem; font-size: 1.5rem; }'
        'p { margin: 0; }'
        '</style>'
        '</head>'
        "<body><main><h1>$title</h1><p>$message</p></main></body>"
        '</html>'
    ) -join "`n"
    $body = [System.Text.Encoding]::UTF8.GetBytes($html)
    $header = [System.Text.Encoding]::ASCII.GetBytes(
        "HTTP/1.1 $status`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n")
    $stream.Write($header, 0, $header.Length)
    $stream.Write($body, 0, $body.Length)
    $stream.Flush()
}

function New-UrlSafeRandomString {
    $randomBytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($randomBytes)
    return ConvertTo-Base64Url $randomBytes
}

function ConvertTo-Base64Url {
    param([byte[]] $bytes)

    return [System.Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}


if ($forceBrowserLogin -and $doNotUseBrowserLogin) {
    throw "ERROR: -ForceBrowserLogin and -DoNotUseBrowserLogin cannot be combined"
}

if ($forceBrowserLogin) {
    $gitlabPersonalAccessToken = $null
}
elseif (-not $gitlabPersonalAccessToken) {
    # try to read token from file
    $gitlabPersonalAccessToken = Get-Content "gl.token" -ErrorAction SilentlyContinue
    if (-not $gitlabPersonalAccessToken) {
        $gitlabPersonalAccessToken = Get-Content "..\gl.token" -ErrorAction SilentlyContinue
    }
}

if (-not $DoNotQueryParameters) {

    Write-Host "*** Querying missing package parameters ***"
    Write-Host "* For vendor name, use a short name, e.g. just 'Microsoft' instead of "
    Write-Host "  'Microsoft Corporation'."
    Write-Host "* For config packages or packages with very simple names (e.g. open source "
    Write-Host "  projects like 'Putty' etc.), vendor name may be left empty."
    Write-Host "* For organic packages, use 'Organic' as vendor name and the full appliction name "
    Write-Host "  incl. vendor as application name, e.g. 'Organic' and 'Microsoft Coding Toolbox'."
    Write-Host

    if (-not $vendorName) {
        $vendorName = (Read-Host "Vendor name").Trim()
    }

    # we really need this, so we loop until we get it
    while (-not $applicationName) {
        $applicationName = (Read-Host "Application name").Trim()
    }

    if (-not $PSBoundParameters.ContainsKey("isMacOsPackage")) {
        $isMacOsPackage = [switch]((Read-Host "Is this a macOS package [y/N] (default is no)") -in "y", "j", "1", "true")
    }

    if (-not $repositoryName) {
        $repoNameDefault = "$vendorName $applicationName".Trim()
        if ($isMacOsPackage) { $repoNameDefault += " macOS" }
        $repositoryName = (Read-Host "Repository name (default: '$repoNameDefault')").Trim()
        if (-not $repositoryName) { $repositoryName = $repoNameDefault }
    }
    if ($isMacOsPackage -and $repositoryName -inotlike "*macOS") { $repositoryName += " macOS" }

    if (-not $repositoryPath) {
        $repoPathDefault = ($repositoryName -ireplace '[-_ ]+', '-' -ireplace '[^a-z0-9-]').Trim('-').ToLowerInvariant()
        $repositoryPath = (Read-Host "Repository path (default: $repoPathDefault)").Trim()
        if (-not $repositoryPath) { $repositoryPath = $repoPathDefault }
    }
    if ($isMacOsPackage -and $repositoryPath -inotlike "*macos") { $repositoryPath += "-macos" }

    if (-not $repositoryNamespace) {
        $repositoryNamespace = Read-Host "Repository namespace (leave empty for 'generic-packages', Format: {customer}-packages)"
    }

    if ((-not $gitlabPersonalAccessToken) -and $doNotUseBrowserLogin) {
        $gitlabPersonalAccessToken = Read-Host "Personal Access Token (to automate, set env var GitLabToken or create gl.token file)"
    }

    if (-not $PSBoundParameters.ContainsKey("GitUseSsh")) {
        $gitUseSsh = [switch]((Read-Host "Use SSH for Git [y/N] (default is https)") -in "y", "j", "1", "true")
    }

}
else {

    if (-not ($applicationName)) {
        throw "ERROR: Need ApplicationName if passing -DoNotQueryParameters"
    }
    if (-not $repositoryName) {
        $repositoryName = "$vendorName $applicationName".Trim()
    }
    if (-not $repositoryPath) {
        $repositoryPath = ($repositoryName -ireplace '[-_ ]+', '-' -ireplace '[^a-z0-9-]').Trim('-').ToLowerInvariant()
    }

}


New-Item $repositoryPath -Type Directory -ErrorAction SilentlyContinue | Out-Null
Set-Location $repositoryPath

if (-not $repositoryNamespace) {
    $repositoryNamespace = "generic-packages"
}

if ($gitUseSsh) {
    $gitRepoPrefix = "git@gitlab.realmjoin.com:"
}
else {
    $gitRepoPrefix = "https://gitlab.realmjoin.com/"
}


if (-not $DoNotCreateRepository) {

    if ($gitlabPersonalAccessToken) {
        $gitLabAccessToken = $gitlabPersonalAccessToken
    }
    elseif ($doNotUseBrowserLogin) {
        throw "ERROR: Need GitlabPersonalAccessToken if passing -DoNotUseBrowserLogin"
    }
    else {
        $gitLabAccessToken = Request-GitLabOAuthAccessToken
    }

    $gitLabApiUriStub = "$gitLabBaseUri/api/v4"
    # bearer authorization works for personal access tokens as well as for OAuth tokens
    $gitLabHeaders = @{ "Authorization" = "Bearer $gitLabAccessToken" }

    $matchingGroups = Invoke-RestMethod "$gitLabApiUriStub/groups?search=$([System.Uri]::EscapeDataString($repositoryNamespace))&all_available=true&per_page=100" -Headers $gitLabHeaders
    # match at beginning of path only
    $matchingGroups = @($matchingGroups | Where-Object { $_.path -ilike "$repositoryNamespace*" })
    if ($matchingGroups.Count -ne 1) {
        Throw "Namespace could not be identified exactly (found $($matchingGroups.full_path -join ', '))."
    }
    $namespace_id = $matchingGroups[0].id;
    $RepositoryNamespace = $matchingGroups[0].full_path

    $postParams = @{ name = $repositoryName; path = $repositoryPath; namespace_id = $namespace_id; lfs_enabled = $true }
    $apiResult = Invoke-RestMethod "$gitLabApiUriStub/projects" -Headers $gitLabHeaders -Method POST -Body $postParams
    if ($gitUseSsh) {
        $repositoryUrl = $apiResult.ssh_url_to_repo
    }
    else {
        $repositoryUrl = $apiResult.http_url_to_repo
    }

    "Successfully created repository $repositoryUrl"
    ""

}
else {

    $repositoryUrl = "$gitRepoPrefix$repositoryNamespace/$repositoryPath.git"

}

Write-Debug "VendorName:          $vendorName"
Write-Debug "ApplicationName:     $applicationName"
Write-Debug "RepositoryName:      $repositoryName"
Write-Debug "RepositoryPath:      $repositoryPath"
Write-Debug "RepositoryNamespace: $repositoryNamespace"

if (-not $DoNotCloneRepository) {

    git clone $repositoryUrl .

}
elseif (-not (Test-Path ".git" -PathType Container)) {

    git init

}


if (-not $DoNotCopyTemplate) {

    if (-not $debugUseLocalTemplates) {

        git clone --depth 1 "$($gitRepoPrefix)common/package-templates.git" "_template"

        Remove-Item "_template\.git" -Recurse -Force
        Copy-Item "_template\*" "." -Recurse -Force
        Remove-Item "_template" -Recurse -Force

    }
    else {
        Copy-Item "$PSScriptRoot\..\package-templates\*" "." -Recurse -Force
    }

    if ((-not $DoNotRunTemplateScript) -and (Test-Path "Jumpstart.ps1")) {
        Write-Host
        & ".\Jumpstart.ps1" -VendorName:$vendorName -ApplicationName:$applicationName -IsMacOsPackage:$isMacOsPackage `
            -RepositoryPath:$RepositoryPath -RepositoryNamespace:$RepositoryNamespace `
            -GitUseSsh:$gitUseSsh @RemainingArgumentsToPassToTemplate
    }

}

# SIG # Begin signature block
# MIIm+gYJKoZIhvcNAQcCoIIm6zCCJucCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCS4Otr0A1+maNg
# yXlcrOscrjm/35As0qtCuCZ2t4uwtaCCDpgwggboMIIE0KADAgECAhB3vQ4Ft1kL
# th1HYVMeP3XtMA0GCSqGSIb3DQEBCwUAMFMxCzAJBgNVBAYTAkJFMRkwFwYDVQQK
# ExBHbG9iYWxTaWduIG52LXNhMSkwJwYDVQQDEyBHbG9iYWxTaWduIENvZGUgU2ln
# bmluZyBSb290IFI0NTAeFw0yMDA3MjgwMDAwMDBaFw0zMDA3MjgwMDAwMDBaMFwx
# CzAJBgNVBAYTAkJFMRkwFwYDVQQKExBHbG9iYWxTaWduIG52LXNhMTIwMAYDVQQD
# EylHbG9iYWxTaWduIEdDQyBSNDUgRVYgQ29kZVNpZ25pbmcgQ0EgMjAyMDCCAiIw
# DQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBAMsg75ceuQEyQ6BbqYoj/SBerjgS
# i8os1P9B2BpV1BlTt/2jF+d6OVzA984Ro/ml7QH6tbqT76+T3PjisxlMg7BKRFAE
# eIQQaqTWlpCOgfh8qy+1o1cz0lh7lA5tD6WRJiqzg09ysYp7ZJLQ8LRVX5YLEeWa
# tSyyEc8lG31RK5gfSaNf+BOeNbgDAtqkEy+FSu/EL3AOwdTMMxLsvUCV0xHK5s2z
# BZzIU+tS13hMUQGSgt4T8weOdLqEgJ/SpBUO6K/r94n233Hw0b6nskEzIHXMsdXt
# HQcZxOsmd/KrbReTSam35sOQnMa47MzJe5pexcUkk2NvfhCLYc+YVaMkoog28vmf
# vpMusgafJsAMAVYS4bKKnw4e3JiLLs/a4ok0ph8moKiueG3soYgVPMLq7rfYrWGl
# r3A2onmO3A1zwPHkLKuU7FgGOTZI1jta6CLOdA6vLPEV2tG0leis1Ult5a/dm2tj
# IF2OfjuyQ9hiOpTlzbSYszcZJBJyc6sEsAnchebUIgTvQCodLm3HadNutwFsDeCX
# pxbmJouI9wNEhl9iZ0y1pzeoVdwDNoxuz202JvEOj7A9ccDhMqeC5LYyAjIwfLWT
# yCH9PIjmaWP47nXJi8Kr77o6/elev7YR8b7wPcoyPm593g9+m5XEEofnGrhO7izB
# 36Fl6CSDySrC/blTAgMBAAGjggGtMIIBqTAOBgNVHQ8BAf8EBAMCAYYwEwYDVR0l
# BAwwCgYIKwYBBQUHAwMwEgYDVR0TAQH/BAgwBgEB/wIBADAdBgNVHQ4EFgQUJZ3Q
# /FkJhmPF7POxEztXHAOSNhEwHwYDVR0jBBgwFoAUHwC/RoAK/Hg5t6W0Q9lWULvO
# ljswgZMGCCsGAQUFBwEBBIGGMIGDMDkGCCsGAQUFBzABhi1odHRwOi8vb2NzcC5n
# bG9iYWxzaWduLmNvbS9jb2Rlc2lnbmluZ3Jvb3RyNDUwRgYIKwYBBQUHMAKGOmh0
# dHA6Ly9zZWN1cmUuZ2xvYmFsc2lnbi5jb20vY2FjZXJ0L2NvZGVzaWduaW5ncm9v
# dHI0NS5jcnQwQQYDVR0fBDowODA2oDSgMoYwaHR0cDovL2NybC5nbG9iYWxzaWdu
# LmNvbS9jb2Rlc2lnbmluZ3Jvb3RyNDUuY3JsMFUGA1UdIAROMEwwQQYJKwYBBAGg
# MgECMDQwMgYIKwYBBQUHAgEWJmh0dHBzOi8vd3d3Lmdsb2JhbHNpZ24uY29tL3Jl
# cG9zaXRvcnkvMAcGBWeBDAEDMA0GCSqGSIb3DQEBCwUAA4ICAQAldaAJyTm6t6E5
# iS8Yn6vW6x1L6JR8DQdomxyd73G2F2prAk+zP4ZFh8xlm0zjWAYCImbVYQLFY4/U
# ovG2XiULd5bpzXFAM4gp7O7zom28TbU+BkvJczPKCBQtPUzosLp1pnQtpFg6bBNJ
# +KUVChSWhbFqaDQlQq+WVvQQ+iR98StywRbha+vmqZjHPlr00Bid/XSXhndGKj0j
# fShziq7vKxuav2xTpxSePIdxwF6OyPvTKpIz6ldNXgdeysEYrIEtGiH6bs+XYXvf
# cXo6ymP31TBENzL+u0OF3Lr8psozGSt3bdvLBfB+X3Uuora/Nao2Y8nOZNm9/Lws
# 80lWAMgSK8YnuzevV+/Ezx4pxPTiLc4qYc9X7fUKQOL1GNYe6ZAvytOHX5OKSBoR
# HeU3hZ8uZmKaXoFOlaxVV0PcU4slfjxhD4oLuvU/pteO9wRWXiG7n9dqcYC/lt5y
# A9jYIivzJxZPOOhRQAyuku++PX33gMZMNleElaeEFUgwDlInCI2Oor0ixxnJpsoO
# qHo222q6YV8RJJWk4o5o7hmpSZle0LQ0vdb5QMcQlzFSOTUpEYck08T7qWPLd0jV
# +mL8JOAEek7Q5G7ezp44UCb0IXFl1wkl1MkHAHq4x/N36MXU4lXQ0x72f1LiSY25
# EXIMiEQmM2YBRN/kMw4h3mKJSAfa9TCCB6gwggWQoAMCAQICDHdRb8udSSOFPOfC
# RDANBgkqhkiG9w0BAQsFADBcMQswCQYDVQQGEwJCRTEZMBcGA1UEChMQR2xvYmFs
# U2lnbiBudi1zYTEyMDAGA1UEAxMpR2xvYmFsU2lnbiBHQ0MgUjQ1IEVWIENvZGVT
# aWduaW5nIENBIDIwMjAwHhcNMjUxMTI3MTUzNzQ4WhcNMjcxMTI4MTUzNzQ4WjCC
# AQwxHTAbBgNVBA8MFFByaXZhdGUgT3JnYW5pemF0aW9uMRIwEAYDVQQFEwlIUkIg
# MTIzODExEzARBgsrBgEEAYI3PAIBAxMCREUxFzAVBgsrBgEEAYI3PAIBAhMGSGVz
# c2VuMSIwIAYLKwYBBAGCNzwCAQETEU9mZmVuYmFjaCBhbSBNYWluMQswCQYDVQQG
# EwJERTEPMA0GA1UECBMGSGVzc2VuMRowGAYDVQQHExFPZmZlbmJhY2ggYW0gTWFp
# bjEZMBcGA1UECQwQS2Fpc2Vyc3RyYcOfZSAzOTEXMBUGA1UEChMOZ2x1ZWNra2Fu
# amEgQUcxFzAVBgNVBAMTDmdsdWVja2thbmphIEFHMIICIjANBgkqhkiG9w0BAQEF
# AAOCAg8AMIICCgKCAgEAiol8Tdae3djHArCHiJ5uV9u/KQTvB0/81SJt581m0hIT
# LLB0kI89eAwPAYEV1nvcLafv2d0dkLUQ8200pnY/RYN75FxcLX4sl9kPPerqNQ8d
# XZTm44s0U0WWtAfqWmO/7Nr7LcQL3XAO7wVwFQ5heLRvmydcuMb9lepdnFtpIPHA
# 97skjNvrqZ603fbGYBlo2wjsomK+0jtJ+tEmAmD5iVhNIwZRb1ZP8hXcs/I38ZIC
# Ww0J5y2RbNrf5jGWNZzpABuZXXEUXlCoVDLtGrcynpu/AmDVzLb2sN8xsJm61Fqg
# MyG7wU83VqsckswOySZOg98dRx/Au6JP2MYvdpKfd4OzHz+e8c007NqQ339/acUE
# k915uwT+TBi8N1w7jU7lTK4oMa/aD1hVc92zGL21pbDNE8SDk9F8V6ZkG89muSUd
# wT5zRZ/novp2h2aRCgguD2v/CauK7ggAb0gWmgijt/rJXV1OBCWhqLi5fjsZLrGo
# 0mtDlscsh9V3+W/FchHNVWgWH2iwaW/VmCUhNEH36FDhWdWVme5YvkBuDce7A7OL
# jXO+kqfbPTcK9/gHrTMEBnFOE5SWylkbuf+e85+EnSc8qnHGjmIpY+ehCO7371e3
# hHrtz5rehWsUPlxy3xDtkFrLnYzUs5tD0kVt5qQPICAv9NfhMOsxZD5qOov4AyMC
# AwEAAaOCAbYwggGyMA4GA1UdDwEB/wQEAwIHgDCBnwYIKwYBBQUHAQEEgZIwgY8w
# TAYIKwYBBQUHMAKGQGh0dHA6Ly9zZWN1cmUuZ2xvYmFsc2lnbi5jb20vY2FjZXJ0
# L2dzZ2NjcjQ1ZXZjb2Rlc2lnbmNhMjAyMC5jcnQwPwYIKwYBBQUHMAGGM2h0dHA6
# Ly9vY3NwLmdsb2JhbHNpZ24uY29tL2dzZ2NjcjQ1ZXZjb2Rlc2lnbmNhMjAyMDBV
# BgNVHSAETjBMMEEGCSsGAQQBoDIBAjA0MDIGCCsGAQUFBwIBFiZodHRwczovL3d3
# dy5nbG9iYWxzaWduLmNvbS9yZXBvc2l0b3J5LzAHBgVngQwBAzAJBgNVHRMEAjAA
# MEcGA1UdHwRAMD4wPKA6oDiGNmh0dHA6Ly9jcmwuZ2xvYmFsc2lnbi5jb20vZ3Nn
# Y2NyNDVldmNvZGVzaWduY2EyMDIwLmNybDATBgNVHSUEDDAKBggrBgEFBQcDAzAf
# BgNVHSMEGDAWgBQlndD8WQmGY8Xs87ETO1ccA5I2ETAdBgNVHQ4EFgQU0irzY9zZ
# lcKSxaxqbiVObGem0c4wDQYJKoZIhvcNAQELBQADggIBAMkTyhDy0N8Kz4L0ZVsd
# O26mRPvDhm9bu8zUnFj2CeFRqbYknoTYqmKRB02CdzYL4vJMHLIRQUQiuIHW3U0C
# tdhIIyhiOFwO+DujpkumR577lDB2Ew6Jjfy3fJAx4C+AknJJ91GX2qpspRXrPaK4
# 46dimmIfR7OEXfbEp7+3lFatXNI0XsoAAC9NKxMVXovR9YPZU98J60Ksp28yq5ef
# 3EFNCI1ySHlHj1gDUOhTdbICQv3+gmyyXEt0cK10PPtOEF7nC9B6WsRxidDQvmqk
# P/Jq4+nVKJAwVqbVi9eMIGXID2Q0GaVLwcHe07CY3+2ieVbM7IGpYDnxb+rEvPgC
# 05L8oYvSkd7CC9BHOV2K5cc6SviTy4j6Wlfhjy1q0wNJ3LqzwzFmyCX88qO3XD+k
# tkLT48lcjIYI+iwtBdAVc9/jGCXU4IGNJyjudvIm54cJHquTscOwxCtG+eW5iMxF
# p2yQCxLpzgLEghAiy1IZWH9u8y7oWJvlyAP70Zb6riYiAs42w/mClT0ODulcfqoo
# Nc5CuKM3ggZOhpF50Q4OJFXpMp825LuMjVGOiunzOlZcCA/sn4G6RUwFLsJNdL8l
# 4aTmxG/SmyCik1bbf390fPWsxZeUJs0Bs/aXU7zf0MOBMqSZS2eHmUpvJCjJ377O
# X9gKLMOy4ZOhctlhJ2D6pDtuMYIXuDCCF7QCAQEwbDBcMQswCQYDVQQGEwJCRTEZ
# MBcGA1UEChMQR2xvYmFsU2lnbiBudi1zYTEyMDAGA1UEAxMpR2xvYmFsU2lnbiBH
# Q0MgUjQ1IEVWIENvZGVTaWduaW5nIENBIDIwMjACDHdRb8udSSOFPOfCRDANBglg
# hkgBZQMEAgEFAKBqMBkGCSqGSIb3DQEJAzEMBgorBgEEAYI3AgEEMBwGCisGAQQB
# gjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3DQEJBDEiBCAK/ELgMwcduCLh
# rVI2pL0PAOz56Idt1KztAzetAOVYrDANBgkqhkiG9w0BAQEFAASCAgCCBqxDQ4yX
# FIuGhGG7brow3QJegcvRBxPHiVveOKrmz+8K1iQD3yheAXOxFrNm3/dyBSIQRu66
# bwM+ewGbw8i8dgDVKRoLdkZdp1iyiJ6wKGEzFgOTpJIbrQjPG8QTnJMchsKkvS5z
# qQZ8+kVc7lK0bpvo0Zru1wZR9i24mY+CynjaMN7IA5BNyzziA5pdUCird0t7qz0m
# oyCj9gAPbXnM58sxmw8YMmI/zwj1dkJzEBoWUJfnX8CqIh0E468Jr/h1lywpd37g
# YL3L3aRsFQAgCxNIiRlKODJ6IUWE+K5kgTWUgENzqhLKi1OWUI39w433T7DtJll/
# whXpm2yovXUcFfgtnzXadA9Tyqc8F1ntwTwZUCLhMePP+q8wl1Y7TFgLKXy7U4jb
# uls7tXlpIOY1FcuPb7p4hj7I9FTduuCbBiGSxYG8vBaJFXZTWBJfiiBNjZQQCmQX
# IedV1v3AsKbfb8MWPR2T+kgOK0nPJk+699gcpBsLutkCpij1bhGVF/Epwqf1PPKC
# MG/pKchOYR/8UPP+Yrqwi+iGxLMaIWpfrdlusxGZI1tugtWZeLgm3c0y8OXp+T19
# OhdC7nUutyoNRerF600f3TjuCylkPJYSeu2ZPBL52e/EGj072eM51RRMRoG1mJux
# Nl2plS9WdSjT4WdulxwM0wyZIxeasu3YxaGCFLEwghStBgorBgEEAYI3AwMBMYIU
# nTCCFJkGCSqGSIb3DQEHAqCCFIowghSGAgEDMQ8wDQYJYIZIAWUDBAIBBQAwggFp
# BgsqhkiG9w0BCRABBKCCAVgEggFUMIIBUAIBAQYKKwYBBAGEWQoDATAxMA0GCWCG
# SAFlAwQCAQUABCCklcSs6GMkZJc85qFnhJQu2et96Q9Fiy8K4KLeDGTtPwIGayAG
# O2dJGBIyMDI2MTIxNzE2NDY1OS4wOVowBIACAfSggemkgeYwgeMxCzAJBgNVBAYT
# AlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xLTArBgNVBAsTJE1pY3Jvc29mdCBJ
# cmVsYW5kIE9wZXJhdGlvbnMgTGltaXRlZDEnMCUGA1UECxMeblNoaWVsZCBUU1Mg
# RVNOOjdBMUEtMDVFMC1EOTQ3MTUwMwYDVQQDEyxNaWNyb3NvZnQgUHVibGljIFJT
# QSBUaW1lIFN0YW1waW5nIEF1dGhvcml0eaCCDykwggeCMIIFaqADAgECAhMzAAAA
# BeXPD/9mLsmHAAAAAAAFMA0GCSqGSIb3DQEBDAUAMHcxCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMTP01pY3Jvc29m
# dCBJZGVudGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0ZSBBdXRob3Jp
# dHkgMjAyMDAeFw0yMDExMTkyMDMyMzFaFw0zNTExMTkyMDQyMzFaMGExCzAJBgNV
# BAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMT
# KU1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMIICIjAN
# BgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAnnznUmP94MWfBX1jtQYioxwe1+eX
# M9ETBb1lRkd3kcFdcG9/sqtDlwxKoVIcaqDb+omFio5DHC4RBcbyQHjXCwMk/l3T
# OYtgoBjxnG/eViS4sOx8y4gSq8Zg49REAf5huXhIkQRKe3Qxs8Sgp02KHAznEa/S
# sah8nWo5hJM1xznkRsFPu6rfDHeZeG1Wa1wISvlkpOQooTULFm809Z0ZYlQ8Lp7i
# 5F9YciFlyAKwn6yjN/kR4fkquUWfGmMopNq/B8U/pdoZkZZQbxNlqJOiBGgCWpx6
# 9uKqKhTPVi3gVErnc/qi+dR8A2MiAz0kN0nh7SqINGbmw5OIRC0EsZ31WF3Uxp3G
# gZwetEKxLms73KG/Z+MkeuaVDQQheangOEMGJ4pQZH55ngI0Tdy1bi69INBV5Kn2
# HVJo9XxRYR/JPGAaM6xGl57Ei95HUw9NV/uC3yFjrhc087qLJQawSC3xzY/EXzsT
# 4I7sDbxOmM2rl4uKK6eEpurRduOQ2hTkmG1hSuWYBunFGNv21Kt4N20AKmbeuSnG
# nsBCd2cjRKG79+TX+sTehawOoxfeOO/jR7wo3liwkGdzPJYHgnJ54UxbckF914Aq
# HOiEV7xTnD1a69w/UTxwjEugpIPMIIE67SFZ2PMo27xjlLAHWW3l1CEAFjLNHd3E
# Q79PUr8FUXetXr0CAwEAAaOCAhswggIXMA4GA1UdDwEB/wQEAwIBhjAQBgkrBgEE
# AYI3FQEEAwIBADAdBgNVHQ4EFgQUa2koOjUvSGNAz3vYr0npPtk92yEwVAYDVR0g
# BE0wSzBJBgRVHSAAMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cubWljcm9zb2Z0
# LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTATBgNVHSUEDDAKBggrBgEF
# BQcDCDAZBgkrBgEEAYI3FAIEDB4KAFMAdQBiAEMAQTAPBgNVHRMBAf8EBTADAQH/
# MB8GA1UdIwQYMBaAFMh+0mqFKhvKGZgEByfPUBBPaKiiMIGEBgNVHR8EfTB7MHmg
# d6B1hnNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NybC9NaWNyb3Nv
# ZnQlMjBJZGVudGl0eSUyMFZlcmlmaWNhdGlvbiUyMFJvb3QlMjBDZXJ0aWZpY2F0
# ZSUyMEF1dGhvcml0eSUyMDIwMjAuY3JsMIGUBggrBgEFBQcBAQSBhzCBhDCBgQYI
# KwYBBQUHMAKGdWh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY2VydHMv
# TWljcm9zb2Z0JTIwSWRlbnRpdHklMjBWZXJpZmljYXRpb24lMjBSb290JTIwQ2Vy
# dGlmaWNhdGUlMjBBdXRob3JpdHklMjAyMDIwLmNydDANBgkqhkiG9w0BAQwFAAOC
# AgEAX4h2x35ttVoVdedMeGj6TuHYRJklFaW4sTQ5r+k77iB79cSLNe+GzRjv4pVj
# JviceW6AF6ycWoEYR0LYhaa0ozJLU5Yi+LCmcrdovkl53DNt4EXs87KDogYb9eGE
# ndSpZ5ZM74LNvVzY0/nPISHz0Xva71QjD4h+8z2XMOZzY7YQ0Psw+etyNZ1Cesuf
# U211rLslLKsO8F2aBs2cIo1k+aHOhrw9xw6JCWONNboZ497mwYW5EfN0W3zL5s3a
# d4Xtm7yFM7Ujrhc0aqy3xL7D5FR2J7x9cLWMq7eb0oYioXhqV2tgFqbKHeDick+P
# 8tHYIFovIP7YG4ZkJWag1H91KlELGWi3SLv10o4KGag42pswjybTi4toQcC/irAo
# dDW8HNtX+cbz0sMptFJK+KObAnDFHEsukxD+7jFfEV9Hh/+CSxKRsmnuiovCWIOb
# +H7DRon9TlxydiFhvu88o0w35JkNbJxTk4MhF/KgaXn0GxdH8elEa2Imq45gaa8D
# +mTm8LWVydt4ytxYP/bqjN49D9NZ81coE6aQWm88TwIf4R4YZbOpMKN0CyejaPNN
# 41LGXHeCUMYmBx3PkP8ADHD1J2Cr/6tjuOOCztfp+o9Nc+ZoIAkpUcA/X2gSMkgH
# APUvIdtoSAHEUKiBhI6JQivRepyvWcl+JYbYbBh7pmgAXVswggefMIIFh6ADAgEC
# AhMzAAAAW0q1jUEybdx0AAAAAABbMA0GCSqGSIb3DQEBDAUAMGExCzAJBgNVBAYT
# AlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1p
# Y3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMB4XDTI2MDEw
# ODE4NTkwNVoXDTI3MDEwNzE4NTkwNVowgeMxCzAJBgNVBAYTAlVTMRMwEQYDVQQI
# EwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3Nv
# ZnQgQ29ycG9yYXRpb24xLTArBgNVBAsTJE1pY3Jvc29mdCBJcmVsYW5kIE9wZXJh
# dGlvbnMgTGltaXRlZDEnMCUGA1UECxMeblNoaWVsZCBUU1MgRVNOOjdBMUEtMDVF
# MC1EOTQ3MTUwMwYDVQQDEyxNaWNyb3NvZnQgUHVibGljIFJTQSBUaW1lIFN0YW1w
# aW5nIEF1dGhvcml0eTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBAJBU
# zBbbnlDXee0B0KD5G4/475thFyfctCyuESTWQXvlLi4Wx/td2qUdeq4ideeg6VWh
# iOHfu3wJV4TUGSRtqh9Ccr1BmiBKv9iuFpgHyIBu5Qx38ZsxwlFeXVS+ZqJJKnXR
# bDNQdcYSoC/6c0hQJ/PH50DBRDQkPXVwyFizLrRH9AlrJeUg7BKeT23zftS8/KOJ
# LvEEbHOF6pSOY3ZVprZUWbWjWwRTmoHaQ/E8vrWtLNyEJ+b089VW1Ikra3t4GTB5
# Wby3CL1K2zYnAxBIvafsKMFyj9OuXHcTPKMDoFSMeamG9MKOMb6uoG1PjdnDgsLP
# 6EOMRSzrLL7jED1mbB9RSd9fhty+HQr6vZgsBn6oUy+YTpNVLskwdtUM82WYAkPz
# tlOt3AiL0qyV7/U3j/uq3vHMjPM0w0340M57Nei0g4BCcMt0dbqoc91VgCb3/36s
# HQANontn1HOF2oLk8190QRS43isHVra8H8sf5+GlqIYsYiCKX04HZiOzZW826nVI
# 6d++8lyTeWmpj90Ua9uPbJhVjwE3oh6tO510ySqmSMSLEN07p3Ibe3E6BAb2w93r
# Wzb26+dpSthbKF4kApofqBsWPX4MEtHKSOftPmVTCQ47tghrVuHia9jY+Hsj01m4
# KW4WtkmVm3L6hMZECMa4sjMxAXz+bX/AJhWTe6TZAgMBAAGjggHLMIIBxzAdBgNV
# HQ4EFgQU7/LqUlWWYhXJdXwgYKx4b8Gv0rYwHwYDVR0jBBgwFoAUa2koOjUvSGNA
# z3vYr0npPtk92yEwbAYDVR0fBGUwYzBhoF+gXYZbaHR0cDovL3d3dy5taWNyb3Nv
# ZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwUHVibGljJTIwUlNBJTIwVGlt
# ZXN0YW1waW5nJTIwQ0ElMjAyMDIwLmNybDB5BggrBgEFBQcBAQRtMGswaQYIKwYB
# BQUHMAKGXWh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY2VydHMvTWlj
# cm9zb2Z0JTIwUHVibGljJTIwUlNBJTIwVGltZXN0YW1waW5nJTIwQ0ElMjAyMDIw
# LmNydDAMBgNVHRMBAf8EAjAAMBYGA1UdJQEB/wQMMAoGCCsGAQUFBwMIMA4GA1Ud
# DwEB/wQEAwIHgDBmBgNVHSAEXzBdMFEGDCsGAQQBgjdMg30BATBBMD8GCCsGAQUF
# BwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL0RvY3MvUmVwb3Np
# dG9yeS5odG0wCAYGZ4EMAQQCMA0GCSqGSIb3DQEBDAUAA4ICAQAAH+zd+XKh4OxX
# YMWFmtgilXAQGctOjCUB1w/uBiC/OXcH3Ia4/XbdUhKzFbaiTbIE6vYZKd1p4u7n
# KOLkawymAMVyuO7LSl6rLKttZIyLhWjTK0zXOz0u4xLq9+bRtBEKJvA6sD5nJwH1
# IO6z1YizyuIRoalMCnbrUixfWxQn4TAmN7t9uk+X2FUThEa3ewzRwhtG+xwaAbLM
# kxRmR24JnfXd1VxKo90+m7Wzuov96Uugx5wZdewiIIm1ZWTj4lCJHup679LcOa7t
# AxJMipVaSltQH9fm9TOKczlfxtWuBcLU4duZfqwgsILsH7PMkcX1zwQzQD0yAtPh
# nYz9KNG125bX+iilOe1S8RHqv2bbBpMpao4kcUvQI6dMgKRvFmm1eLbhSNOQplDM
# TGD1tNVdNGkI96jUu+troUjWMMi46TQfBAHxtDTpRhIu/87vAVQ8Z6RHhFxesz4E
# d5JThaIQRAy6GcO/Jk+QzDzoZ0arRIkIsGJ7rZgOVAjx9ctfw8lH9RfjcwB3wdGB
# YNMNVJqQpUai2Taddf5pXzTZEHIqLEF53SrBjIeInoQrP7U5VlXiMQsxewLdINrA
# E2l2TR3KBikb+RQRygbTp8jj2yiC0NCUwG+K+ndglN5RMbXjFW6aKa59Xq+b8XzK
# /DK+AJtgOpHgJv8Qrk62A+twOVLOpjGCA9QwggPQAgEBMHgwYTELMAkGA1UEBhMC
# VVMxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEyMDAGA1UEAxMpTWlj
# cm9zb2Z0IFB1YmxpYyBSU0EgVGltZXN0YW1waW5nIENBIDIwMjACEzMAAABbSrWN
# QTJt3HQAAAAAAFswDQYJYIZIAWUDBAIBBQCgggEtMBoGCSqGSIb3DQEJAzENBgsq
# hkiG9w0BCRABBDAvBgkqhkiG9w0BCQQxIgQgiHv8e5YPn4RmAOXh8/wR2k+HrGQi
# EjP88pKtYtwScVgwgd0GCyqGSIb3DQEJEAIvMYHNMIHKMIHHMIGgBCAvMQNVXZ0b
# 0xxlGw8X/3IEybObuT6a5W1d61CW+cGD7zB8MGWkYzBhMQswCQYDVQQGEwJVUzEe
# MBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3Nv
# ZnQgUHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMAITMwAAAFtKtY1BMm3c
# dAAAAAAAWzAiBCDBhGmj3KbnvCWHmwkuwU7BAct3lqhphJ9vh5d6bYWT3zANBgkq
# hkiG9w0BAQsFAASCAgAruBdh5l/B3VTETy+oH8qVBwabfODz29aMQmqMP9IPcmNq
# K6FSIbbKjIdpO6AmUw5SYguCR7LaN1WgAuCW2mEdS4u3QP+015dWt5NWWctt1gVu
# +/gSLvlszG7C7b8ZcmuOJZigtw/NB25jDkINVClYx/H7oKf3Q4zLCoerIClISDz1
# CFDITaY3kTIlocaspQvJJSYW+EVH/ZcQo3yxfucWKs32ggLItheUZoudNQ4ekIwJ
# gUTcbcyfsq8QqJG7qONyXRRwK9YJUYyFK0l7ZBCR43F4O3FX947ThL9yOsupmSrZ
# SCLafdlEAZsObg7sVGmqJymBt7ZqaRcvATNeBpQBtldeF3JwXUuRGeW5IKEqtnRC
# RMoCZ2dgfimxHxmMUXBe5soW7M3cQhPVRmD7rc15m+GtqG5t/bxh9958BtHIvJ9S
# Cyct+l52tJFbr9qJfGbUI588HUZj99eQUTuFh44Aa64I2O6p66iZQtN5AhztfNW/
# W/YpLz8V5kvOBydDn79NotYqu0CozlE34wwR2nfRYD1yHyhdP+pGAMe6OemjT1Yb
# xfoMUI0roGtjKnJQCMRh7qw9qJjiZ3ZZuqrgnyHoAqaU1e5JJMtaflSQ+JYI1BIq
# yE1AbNc4+DRlJ78gMTi3eOCxJOVbanJzZshkcoaeHS/dBYSSnfP9Meu5BJqr7Q==
# SIG # End signature block

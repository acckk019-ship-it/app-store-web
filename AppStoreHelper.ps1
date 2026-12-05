# AppStoreHelper.ps1
# Set UTF-8 encoding for console output
$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Ensure folders exist
$baseDir = Get-Location
$uploadsDir = Join-Path $baseDir "uploads"
$iconsDir = Join-Path $uploadsDir "icons"
$bannersDir = Join-Path $uploadsDir "banners"
$screensDir = Join-Path $uploadsDir "screenshots"
$appsDir = Join-Path $uploadsDir "apps"
$webDir = Join-Path $uploadsDir "web"

New-Item -ItemType Directory -Force -Path $iconsDir | Out-Null
New-Item -ItemType Directory -Force -Path $bannersDir | Out-Null
New-Item -ItemType Directory -Force -Path $screensDir | Out-Null
New-Item -ItemType Directory -Force -Path $appsDir | Out-Null
New-Item -ItemType Directory -Force -Path $webDir | Out-Null

$appsJsonPath = Join-Path $baseDir "apps.json"
$baseDirFull = [System.IO.Path]::GetFullPath($baseDir.ToString()).TrimEnd('\') + '\'

# --- UTF-8 safe JSON helpers ---------------------------------------------
# Windows PowerShell 5.1's Get-Content reads files WITHOUT a BOM using the
# system code page (e.g. Japanese Shift-JIS), which garbled Arabic text.
# Always read and write JSON as UTF-8 explicitly.
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Read-JsonFile($path) {
    $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    return ($text.TrimStart([char]0xFEFF) | ConvertFrom-Json)
}

function Write-AppsJson($appsList) {
    # -InputObject + @() keeps it a JSON array even with a single app
    $json = ConvertTo-Json -InputObject @($appsList) -Depth 10
    [System.IO.File]::WriteAllText($appsJsonPath, $json, $utf8Bom)
}

# MIME Types mapping
$mimeTypes = @{
    ".html" = "text/html; charset=utf-8"
    ".htm"  = "text/html; charset=utf-8"
    ".css"  = "text/css; charset=utf-8"
    ".mjs"  = "application/javascript; charset=utf-8"
    ".csv"  = "text/csv; charset=utf-8"
    ".xml"  = "application/xml; charset=utf-8"
    ".wasm" = "application/wasm"
    ".mp3"  = "audio/mpeg"
    ".wav"  = "audio/wav"
    ".ogg"  = "audio/ogg"
    ".mp4"  = "video/mp4"
    ".webm" = "video/webm"
    ".woff" = "font/woff"
    ".woff2" = "font/woff2"
    ".ttf"  = "font/ttf"
    ".otf"  = "font/otf"
    ".glb"  = "model/gltf-binary"
    ".gltf" = "model/gltf+json"
    ".pdf"  = "application/pdf"
    ".js"   = "application/javascript; charset=utf-8"
    ".json" = "application/json; charset=utf-8"
    ".md"   = "text/plain; charset=utf-8"
    ".txt"  = "text/plain; charset=utf-8"
    ".png"  = "image/png"
    ".jpg"  = "image/jpeg"
    ".jpeg" = "image/jpeg"
    ".gif"  = "image/gif"
    ".webp" = "image/webp"
    ".ico"  = "image/x-icon"
    ".svg"  = "image/svg+xml"
    ".zip"  = "application/zip"
    ".apk"  = "application/vnd.android.package-archive"
    ".exe"  = "application/x-msdownload"
    ".msi"  = "application/octet-stream"
}

# Start HTTP Listener
$port = 8080
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$port/")
try {
    $listener.Start()
} catch {
    Write-Host "Error starting HTTP listener on port $($port): $_"
    exit 1
}

Write-Host "========================================================"
Write-Host "  App Store Local Admin Helper is running"
Write-Host "  URL: http://localhost:$port/index.html"
Write-Host "========================================================"
Write-Host "  - Uploads are saved to the local folder."
Write-Host "  - Code changes are automatically committed & pushed."
Write-Host "  - Passcode is read from config.json."
Write-Host "  - Close this window or press Ctrl+C to stop."
Write-Host "========================================================"

# Open local page in browser
Start-Process "http://localhost:$port/index.html"

# Helper function to parse Base64 data URLs and save to files
function Save-Base64File($base64Data, $targetFolder, $filenamePrefix, $defaultExt, $originalName = "") {
    if ([string]::IsNullOrEmpty($base64Data)) { return "" }

    # regex to split mime type and base64 string (mime may be empty for unknown files)
    if ($base64Data -match '^data:(?<mime>[^;,]*)(;[^,]*)?;base64,(?<data>.+)$') {
        $mime = $Matches.mime
        $data = $Matches.data

        # Prefer the original file's extension (keeps .apk as .apk, not .zip)
        $ext = $defaultExt
        $origExt = ""
        if ($originalName) { $origExt = [System.IO.Path]::GetExtension($originalName).ToLower() }
        if ($origExt -match '^\.[a-z0-9]{1,8}$') {
            $ext = $origExt
        } elseif ($mime) {
            foreach ($key in $mimeTypes.Keys) {
                if ($mimeTypes[$key].StartsWith($mime)) {
                    $ext = $key
                    break
                }
            }
        }

        # Sanitize filename prefix (non-Latin names like Arabic become "app")
        $safePrefix = $filenamePrefix -replace '[^a-zA-Z0-9_\-]', '_'
        if (($safePrefix -replace '[_\-]', '') -eq '') { $safePrefix = "app" }
        $filename = "${safePrefix}_$((Get-Date).Ticks)$ext"
        $filePath = Join-Path $targetFolder $filename
        $bytes = [System.Convert]::FromBase64String($data)
        [System.IO.File]::WriteAllBytes($filePath, $bytes)
        
        # return relative path for web use (Windows backslash to web forward slash)
        $relPath = $filePath.Replace($baseDir, "").Replace("\", "/").TrimStart("/")
        return $relPath
    }
    return $base64Data # return as-is if it's already a URL
}

# Save an HTML app (one .html file, or a whole folder of files) into
# uploads/web/<appId>/<version>/ . $files is a list of
# @{ path = "index.html" or "sounds/click.mp3"; data = "data:...;base64,..." }.
# Returns the web path of the page to open (index.html if there is one,
# otherwise the first .html file).
function Save-WebFiles($files, $appId, $version) {
    $safeId = ($appId -replace '[^a-zA-Z0-9_\-]', '_')
    $safeVer = ($version -replace '[^a-zA-Z0-9_\-\.]', '_').Trim('.')
    if (-not $safeVer) { $safeVer = "v" + (Get-Date).Ticks }
    $target = Join-Path (Join-Path $webDir $safeId) $safeVer
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    $targetFull = [System.IO.Path]::GetFullPath($target).TrimEnd('\') + '\'
    $htmlPaths = @()

    foreach ($f in @($files)) {
        if (-not $f -or -not $f.path -or -not $f.data) { continue }
        # Clean every folder/file name and drop "." and ".." parts
        $parts = @()
        foreach ($seg in ($f.path -split '[\\/]+')) {
            $clean = ($seg -replace '[<>:"|?*\x00-\x1f]', '_').Trim().TrimEnd('.')
            if ($clean -and $clean -ne '.' -and $clean -ne '..') { $parts += $clean }
        }
        if ($parts.Count -eq 0) { continue }
        $dest = [System.IO.Path]::GetFullPath((Join-Path $target ($parts -join '\')))
        if (-not $dest.StartsWith($targetFull, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($f.data -notmatch '^data:[^,]*;base64,(?<b64>.*)$') { continue }
        $bytes = [System.Convert]::FromBase64String($Matches.b64)
        New-Item -ItemType Directory -Force -Path ([System.IO.Path]::GetDirectoryName($dest)) | Out-Null
        [System.IO.File]::WriteAllBytes($dest, $bytes)
        $web = $dest.Substring($baseDirFull.Length).Replace('\', '/')
        if ($web -match '\.html?$') { $htmlPaths += $web }
    }

    if ($htmlPaths.Count -eq 0) { throw "No .html file was found in the upload." }
    $entry = $htmlPaths | Where-Object { $_ -match '/index\.html?$' } | Sort-Object Length | Select-Object -First 1
    if (-not $entry) { $entry = $htmlPaths | Sort-Object Length | Select-Object -First 1 }
    return $entry
}

# Turn "true"/"false"/$true/$null into a real boolean (default when missing)
function To-Bool($value, $default) {
    if ($null -eq $value -or "$value" -eq "") { return $default }
    try { return [System.Convert]::ToBoolean($value) } catch { return $default }
}

# Helper to load and validate passcode from config.json
function Test-Passcode($clientPasscode) {
    $configPath = Join-Path $baseDir "config.json"
    if (Test-Path $configPath) {
        try {
            $config = Read-JsonFile $configPath
            if ($config.passcode) {
                return $config.passcode.ToString().Trim() -eq $clientPasscode.ToString().Trim()
            }
        } catch {
            Write-Host "Warning: Failed to parse config.json. Rejecting passcode."
        }
    }
    # Fallback default passcode if config doesn't exist/is broken
    return "1234" -eq $clientPasscode.ToString().Trim()
}

while ($listener.IsListening) {
    try {
        $context = $listener.GetContext()
    } catch {
        # Listener was stopped
        break
    }
    
    $req = $context.Request
    $res = $context.Response
    
    $rawPath = $req.Url.LocalPath
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $($req.HttpMethod) $rawPath"
    
    if ($req.HttpMethod -eq "GET" -and $rawPath -ne "/api/control") {
        # Serve static files
        $relPath = $rawPath.TrimStart("/")
        if ([string]::IsNullOrEmpty($relPath)) { $relPath = "index.html" }
        
        # Resolve to a real absolute path, then prevent directory traversal
        try {
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $baseDir $relPath))
        } catch {
            $fullPath = ""
        }
        if (-not $fullPath.StartsWith($baseDirFull, [System.StringComparison]::OrdinalIgnoreCase) -or $relPath -match '(^|/)\.git(/|$)' -or $relPath -ieq 'config.json') {
            $res.StatusCode = 403
            $res.Close()
            continue
        }
        
        if (Test-Path $fullPath -PathType Leaf) {
            $ext = [System.IO.Path]::GetExtension($fullPath).ToLower()
            $mime = $mimeTypes[$ext]
            if (-not $mime) { $mime = "application/octet-stream" }
            $res.ContentType = $mime
            
            try {
                $bytes = [System.IO.File]::ReadAllBytes($fullPath)
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            } catch {
                $res.StatusCode = 500
            }
        } else {
            $res.StatusCode = 404
            $errorMessage = "File not found"
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errorMessage)
            $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
        }
        $res.Close()
    }
    elseif ($req.HttpMethod -eq "POST" -and $rawPath -eq "/api/upload") {
        # Handle new app upload
        try {
            $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            $app = ConvertFrom-Json $body
            
            # Validate passcode
            if (-not (Test-Passcode $app.passcode)) {
                Write-Host "Upload rejected: Invalid passcode."
                $res.StatusCode = 401
                $res.ContentType = "application/json"
                $responseObj = @{ success = $false; error = "Invalid admin passcode." }
                $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
                $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
                $res.Close()
                continue
            }
            
            Write-Host "Processing upload for: $($app.name)"
            
            # Save files and get relative paths
            $iconPath = Save-Base64File $app.icon $iconsDir "$($app.name)_icon" ".png"
            $bannerPath = Save-Base64File $app.banner $bannersDir "$($app.name)_banner" ".png"
            
            $screenshotPaths = @()
            $idx = 1
            foreach ($s in $app.screenshots) {
                $sUrl = Save-Base64File $s $screensDir "$($app.name)_screen_$idx" ".png"
                if ($sUrl) { $screenshotPaths += $sUrl }
                $idx++
            }
            
            $newId = "app-$((Get-Date).Ticks)"
            $appType = if ($app.type -eq "web") { "web" } else { "file" }
            $allowDownload = To-Bool $app.allowDownload $true

            $appFilePath = ""
            if ($appType -eq "web" -and $app.webFiles) {
                # HTML app: save the page (and its files) so anyone can open it in the store
                $appFilePath = Save-WebFiles $app.webFiles $newId $app.version
            } elseif ($app.file) {
                $appFilePath = Save-Base64File $app.file $appsDir "$($app.name)_app" ".zip" $app.fileName
            }

            # Final download URL
            $finalUrl = $appFilePath
            if ([string]::IsNullOrEmpty($finalUrl)) {
                $finalUrl = $app.url
            }
            
            # Read existing apps.json
            $existingApps = @()
            if (Test-Path $appsJsonPath) {
                $existingApps = @(Read-JsonFile $appsJsonPath)
            }
            
            # Create new app object
            $newApp = @{
                id = $newId
                type = $appType
                allowDownload = $allowDownload
                name = $app.name
                developer = $app.developer
                category = $app.category
                platform = $app.platform
                icon = $iconPath
                banner = $bannerPath
                screenshots = $screenshotPaths
                description = $app.description
                rating = $null
                ratingCount = "0"
                downloads = "0"
                versions = @(
                    @{
                        version = $app.version
                        notes = if ($app.notes) { $app.notes } else { "Initial release." }
                        url = $finalUrl
                        size = if ($app.size) { $app.size } else { "Unknown size" }
                        date = (Get-Date -Format "yyyy-MM-dd")
                    }
                )
            }
            
            # Prepend new app to array
            $updatedApps = ,$newApp + $existingApps
            
            # Save back to apps.json (UTF-8)
            Write-AppsJson $updatedApps

            Write-Host "App saved locally. Committing and pushing to GitHub..."
            
            # Git integration
            git add .
            git commit -m "Upload app: $($app.name) v$($app.version)"
            git push
            
            Write-Host "Sync complete!"
            
            $res.ContentType = "application/json"
            $responseObj = @{ success = $true }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        } catch {
            Write-Host "Error during upload: $_"
            $res.StatusCode = 500
            $res.ContentType = "application/json"
            $responseObj = @{ success = $false; error = $_.Exception.Message }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        }
        $res.Close()
    }
    elseif ($req.HttpMethod -eq "POST" -and $rawPath -eq "/api/add-version") {
        # Handle adding a version to an existing app
        try {
            $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            $payload = ConvertFrom-Json $body
            
            # Validate passcode
            if (-not (Test-Passcode $payload.passcode)) {
                Write-Host "Add version rejected: Invalid passcode."
                $res.StatusCode = 401
                $res.ContentType = "application/json"
                $responseObj = @{ success = $false; error = "Invalid admin passcode." }
                $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
                $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
                $res.Close()
                continue
            }
            
            Write-Host "Adding version $($payload.version) for App ID: $($payload.appId)"
            
            # Read existing apps.json
            if (-not (Test-Path $appsJsonPath)) {
                throw "apps.json database not found."
            }
            $existingApps = @(Read-JsonFile $appsJsonPath)

            # Find and update the app
            $found = $false
            foreach ($app in $existingApps) {
                if ($app.id -eq $payload.appId) {
                    $found = $true

                    # Save an attached file for this version, if one was sent
                    $verUrl = $payload.url
                    if ($payload.webFiles) {
                        $verUrl = Save-WebFiles $payload.webFiles $app.id $payload.version
                    } elseif ($payload.file) {
                        $verUrl = Save-Base64File $payload.file $appsDir "$($app.id)_v$($payload.version)" ".zip" $payload.fileName
                    }

                    # Create new version object
                    $newVersion = @{
                        version = $payload.version
                        notes = if ($payload.notes) { $payload.notes } else { "Version update." }
                        url = if ($verUrl) { $verUrl } else { "#" }
                        size = if ($payload.size) { $payload.size } else { "" }
                        date = (Get-Date -Format "yyyy-MM-dd")
                    }
                    
                    # Prepend new version
                    $app.versions = ,$newVersion + @($app.versions)
                    break
                }
            }

            if (-not $found) {
                throw "App with ID $($payload.appId) not found."
            }

            # Save back to apps.json (UTF-8)
            Write-AppsJson $existingApps
            
            Write-Host "Version saved locally. Committing and pushing to GitHub..."
            
            # Git integration
            git add .
            git commit -m "Add version $($payload.version) to app ID $($payload.appId)"
            git push
            
            Write-Host "Sync complete!"
            
            $res.ContentType = "application/json"
            $responseObj = @{ success = $true }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        } catch {
            Write-Host "Error during add-version: $_"
            $res.StatusCode = 500
            $res.ContentType = "application/json"
            $responseObj = @{ success = $false; error = $_.Exception.Message }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        }
        $res.Close()
    }
    elseif ($req.HttpMethod -eq "GET" -and $rawPath -eq "/api/control") {
        # Fetch the current remote control settings
        try {
            $controlPath = Join-Path $baseDir "control.json"
            $content = "{}"
            if (Test-Path $controlPath) {
                $content = [System.IO.File]::ReadAllText($controlPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
            }
            $res.ContentType = "application/json; charset=utf-8"
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes($content)
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        } catch {
            $res.StatusCode = 500
            $res.ContentType = "application/json"
            $responseObj = @{ success = $false; error = $_.Exception.Message }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        }
        $res.Close()
    }
    elseif ($req.HttpMethod -eq "POST" -and $rawPath -eq "/api/control") {
        # Update remote control settings (control.json) and push to GitHub
        try {
            $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            $payload = ConvertFrom-Json $body
            
            # Validate passcode
            if (-not (Test-Passcode $payload.passcode)) {
                Write-Host "Control update rejected: Invalid passcode."
                $res.StatusCode = 401
                $res.ContentType = "application/json"
                $responseObj = @{ success = $false; error = "Invalid admin passcode." }
                $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
                $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
                $res.Close()
                continue
            }
            
            Write-Host "Updating remote control settings..."
            
            $controlObj = @{
                latestVersion           = $payload.latestVersion.ToString().Trim()
                latestVersionName       = $payload.latestVersionName.ToString().Trim()
                updateMessage           = $payload.updateMessage.ToString().Trim()
                updateUrl               = $payload.updateUrl.ToString().Trim()
                forceClose              = [System.Convert]::ToBoolean($payload.forceClose)
                forceCloseMessage       = $payload.forceCloseMessage.ToString().Trim()
                underDevelopment        = [System.Convert]::ToBoolean($payload.underDevelopment)
                underDevelopmentMessage = $payload.underDevelopmentMessage.ToString().Trim()
                lastUpdated             = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            }
            
            $controlPath = Join-Path $baseDir "control.json"
            [System.IO.File]::WriteAllText($controlPath, ($controlObj | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
            
            Write-Host "control.json saved locally. Committing and pushing to GitHub..."
            
            # Git integration
            git add control.json
            git commit -m "Update app remote control parameters"
            git push
            
            Write-Host "Sync complete!"
            
            $res.ContentType = "application/json"
            $responseObj = @{ success = $true }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        } catch {
            Write-Host "Error during control update: $_"
            $res.StatusCode = 500
            $res.ContentType = "application/json"
            $responseObj = @{ success = $false; error = $_.Exception.Message }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        }
        $res.Close()
    }
    elseif ($req.HttpMethod -eq "POST" -and $rawPath -eq "/api/app-settings") {
        # Change an app's settings (for now: downloads on/off) and push to GitHub
        try {
            $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            $payload = ConvertFrom-Json $body

            if (-not (Test-Passcode $payload.passcode)) {
                Write-Host "App settings rejected: Invalid passcode."
                $res.StatusCode = 401
                $res.ContentType = "application/json"
                $responseObj = @{ success = $false; error = "Invalid admin passcode." }
                $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
                $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
                $res.Close()
                continue
            }

            if (-not (Test-Path $appsJsonPath)) { throw "apps.json database not found." }
            $existingApps = @(Read-JsonFile $appsJsonPath)
            $target = $existingApps | Where-Object { $_.id -eq $payload.appId } | Select-Object -First 1
            if (-not $target) { throw "App with ID $($payload.appId) not found." }

            $allow = To-Bool $payload.allowDownload $true
            $target | Add-Member -NotePropertyName allowDownload -NotePropertyValue $allow -Force
            Write-AppsJson $existingApps

            $state = if ($allow) { "on" } else { "off" }
            Write-Host "Downloads turned $state for App ID: $($payload.appId). Committing and pushing to GitHub..."
            git add apps.json
            git commit -m "Turn downloads $state for app ID $($payload.appId)"
            git push
            Write-Host "Sync complete!"

            $res.ContentType = "application/json"
            $responseObj = @{ success = $true; allowDownload = $allow }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        } catch {
            Write-Host "Error during app settings update: $_"
            $res.StatusCode = 500
            $res.ContentType = "application/json"
            $responseObj = @{ success = $false; error = $_.Exception.Message }
            $resBytes = [System.Text.Encoding]::UTF8.GetBytes(($responseObj | ConvertTo-Json))
            $res.OutputStream.Write($resBytes, 0, $resBytes.Length)
        }
        $res.Close()
    } else {
        $res.StatusCode = 405
        $res.Close()
    }
}

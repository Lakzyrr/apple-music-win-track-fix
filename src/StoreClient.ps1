[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:StoreProductId = '9PFHDD62MXS1'
$script:StorePackageName = 'AppleInc.AppleMusicWin'
$script:FallbackWuCategoryId = 'cf497837-70f4-4c2a-9b9d-3d5767379bb1'
$script:Fe3Url = 'https://fe3.delivery.mp.microsoft.com/ClientWebService/client.asmx'
$script:Fe3SecuredUrl = 'https://fe3.delivery.mp.microsoft.com/ClientWebService/client.asmx/secured'

function New-Fe3SoapHeader {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)][string]$To
    )
    $now = [DateTime]::UtcNow
    $created = $now.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $expires = $now.AddMinutes(5).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $msgId = [Guid]::NewGuid().ToString()
    return @"
<s:Header>
  <a:Action s:mustUnderstand="1">http://www.microsoft.com/SoftwareDistribution/Server/ClientWebService/$Action</a:Action>
  <a:MessageID>urn:uuid:$msgId</a:MessageID>
  <a:To s:mustUnderstand="1">$To</a:To>
  <o:Security s:mustUnderstand="1" xmlns:o="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd">
    <Timestamp xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">
      <Created>$created</Created>
      <Expires>$expires</Expires>
    </Timestamp>
    <wuws:WindowsUpdateTicketsToken wsu:id="ClientMSA" xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd" xmlns:wuws="http://schemas.microsoft.com/msus/2014/10/WindowsUpdateAuthorization">
      <TicketType Name="MSA" Version="1.0" Policy="MBI_SSL"><user/></TicketType>
    </wuws:WindowsUpdateTicketsToken>
  </o:Security>
</s:Header>
"@
}

function Invoke-Fe3Request {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Body
    )
    $resp = Invoke-WebRequest -Uri $Url -Method Post -ContentType 'application/soap+xml; charset=utf-8' -Body $Body -UseBasicParsing -TimeoutSec 30
    return [xml]$resp.Content
}

function Get-AppleMusicWuCategoryId {
    $url = "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds=$($script:StoreProductId)&market=US&languages=en-US&MS-CV=DGU1mcuYo0WMMp+F.1"
    try {
        $resp = Invoke-RestMethod -Uri $url -Headers @{ 'User-Agent' = 'Windows-Update-Agent' } -TimeoutSec 20
        foreach ($sku in $resp.Products[0].DisplaySkuAvailabilities) {
            $wuId = $sku.Sku.Properties.FulfillmentData.WuCategoryId
            if ($wuId) { return [string]$wuId }
        }
    } catch {
        Write-Verbose "DisplayCatalog lookup failed, using fallback WuCategoryId: $($_.Exception.Message)"
    }
    return $script:FallbackWuCategoryId
}

function Get-LatestAppleMusicRelease {
    $wuCategoryId = Get-AppleMusicWuCategoryId
    $created = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')

    $cookieBody = @"
<s:Envelope xmlns:a="http://www.w3.org/2005/08/addressing" xmlns:s="http://www.w3.org/2003/05/soap-envelope">
$(New-Fe3SoapHeader -Action 'GetCookie' -To $script:Fe3Url)
  <s:Body>
    <GetCookie xmlns="http://www.microsoft.com/SoftwareDistribution/Server/ClientWebService">
      <oldCookie><Expiration>$created</Expiration></oldCookie>
      <lastChange>$created</lastChange>
      <currentTime>$created</currentTime>
      <protocolVersion>1.81</protocolVersion>
    </GetCookie>
  </s:Body>
</s:Envelope>
"@
    $cookieXml = Invoke-Fe3Request -Url $script:Fe3Url -Body $cookieBody
    $cookieData = $cookieXml.GetElementsByTagName('EncryptedData')[0].InnerText
    $cookieExp = $cookieXml.GetElementsByTagName('Expiration')[0].InnerText

    $deviceAttrs = 'E:BranchReadinessLevel=CBB&amp;CurrentBranch=rs4_release&amp;FlightRing=Retail&amp;InstallationType=Client&amp;OSSkuId=48&amp;OSArchitecture=AMD64&amp;OSVersion=10.0.26100.1&amp;DeviceFamily=Windows.Desktop'
    $callerAttrs = 'E:Interactive=1&amp;IsSeeker=1&amp;Acquisition=1&amp;SheddingSequenceNumber=1&amp;Id=Acquisition%3BMicrosoft.WindowsStore_8wekyb3d8bbwe&amp;'

    $syncBody = @"
<s:Envelope xmlns:a="http://www.w3.org/2005/08/addressing" xmlns:s="http://www.w3.org/2003/05/soap-envelope">
$(New-Fe3SoapHeader -Action 'SyncUpdates' -To $script:Fe3Url)
  <s:Body>
    <SyncUpdates xmlns="http://www.microsoft.com/SoftwareDistribution/Server/ClientWebService">
      <cookie><Expiration>$cookieExp</Expiration><EncryptedData>$cookieData</EncryptedData></cookie>
      <parameters>
        <ExpressQuery>false</ExpressQuery>
        <InstalledNonLeafUpdateIDs>
          <int>1</int><int>2</int><int>3</int><int>11</int><int>19</int><int>2359974</int><int>5169044</int><int>8788830</int><int>23110993</int><int>23110994</int><int>59830006</int><int>59830007</int><int>59830008</int><int>60484010</int><int>62450018</int><int>62450019</int><int>62450020</int><int>98959022</int><int>98959023</int><int>98959024</int><int>98959025</int><int>98959026</int><int>129905029</int><int>130040030</int><int>130040031</int><int>130040032</int><int>130040033</int><int>138372035</int><int>138372036</int><int>139536037</int><int>158941041</int><int>158941042</int><int>158941043</int><int>158941044</int>
        </InstalledNonLeafUpdateIDs>
        <OtherCachedUpdateIDs/>
        <SkipSoftwareSync>false</SkipSoftwareSync>
        <NeedTwoGroupOutOfSyncUpdates>true</NeedTwoGroupOutOfSyncUpdates>
        <FilterAppCategoryIds><CategoryIdentifier><Id>$wuCategoryId</Id></CategoryIdentifier></FilterAppCategoryIds>
        <TreatAppCategoryIdsAsInstalled>true</TreatAppCategoryIdsAsInstalled>
        <AlsoPerformRegularSync>false</AlsoPerformRegularSync>
        <ComputerSpec/>
        <ExtendedUpdateInfoParameters>
          <XmlUpdateFragmentTypes><XmlUpdateFragmentType>Extended</XmlUpdateFragmentType></XmlUpdateFragmentTypes>
          <Locales><string>en-US</string></Locales>
        </ExtendedUpdateInfoParameters>
        <ClientPreferredLanguages><string>en-US</string></ClientPreferredLanguages>
        <ProductsParameters>
          <SyncCurrentVersionOnly>false</SyncCurrentVersionOnly>
          <DeviceAttributes>$deviceAttrs</DeviceAttributes>
          <CallerAttributes>$callerAttrs</CallerAttributes>
          <Products/>
        </ProductsParameters>
      </parameters>
    </SyncUpdates>
  </s:Body>
</s:Envelope>
"@
    $syncXml = Invoke-Fe3Request -Url $script:Fe3Url -Body $syncBody

    $candidates = @()
    foreach ($uInfo in $syncXml.GetElementsByTagName('UpdateInfo')) {
        $xmlNode = $uInfo['Xml']
        if (-not $xmlNode) { continue }
        $raw = $xmlNode.InnerText
        if ($raw -notmatch 'PackageMoniker="([^"]*AppleInc\.AppleMusicWin_([^"_]+)_[^"]*)"') { continue }
        $moniker = $Matches[1]
        $verText = $Matches[2]
        if ($raw -notmatch 'UpdateID="([^"]+)"\s+RevisionNumber="([^"]+)"') { continue }
        $updId = $Matches[1]
        $rev = $Matches[2]
        try {
            $verObj = [version]$verText
        } catch {
            continue
        }
        $candidates += [pscustomobject]@{
            Version        = $verObj
            PackageMoniker = $moniker
            UpdateId       = $updId
            RevisionNumber = $rev
        }
    }

    if ($candidates.Count -eq 0) {
        throw "No Apple Music package found in Microsoft Store FE3 response."
    }

    $latest = $candidates | Sort-Object -Property Version -Descending | Select-Object -First 1

    $extBody = @"
<s:Envelope xmlns:a="http://www.w3.org/2005/08/addressing" xmlns:s="http://www.w3.org/2003/05/soap-envelope">
$(New-Fe3SoapHeader -Action 'GetExtendedUpdateInfo2' -To $script:Fe3SecuredUrl)
  <s:Body>
    <GetExtendedUpdateInfo2 xmlns="http://www.microsoft.com/SoftwareDistribution/Server/ClientWebService">
      <updateIDs>
        <UpdateIdentity>
          <UpdateID>$($latest.UpdateId)</UpdateID>
          <RevisionNumber>$($latest.RevisionNumber)</RevisionNumber>
        </UpdateIdentity>
      </updateIDs>
      <infoTypes>
        <XmlUpdateFragmentType>FileUrl</XmlUpdateFragmentType>
        <XmlUpdateFragmentType>FileDecryption</XmlUpdateFragmentType>
      </infoTypes>
      <deviceAttributes>$deviceAttrs</deviceAttributes>
    </GetExtendedUpdateInfo2>
  </s:Body>
</s:Envelope>
"@
    $extXml = Invoke-Fe3Request -Url $script:Fe3SecuredUrl -Body $extBody

    $best = $null
    foreach ($fl in $extXml.GetElementsByTagName('FileLocation')) {
        $urlNode = $fl['Url']
        $digestNode = $fl['FileDigest']
        if (-not $urlNode -or -not $digestNode) { continue }
        $fileUrl = $urlNode.InnerText
        $digest = $digestNode.InnerText
        if ($fileUrl -notmatch 'delivery\.mp\.microsoft\.com') { continue }

        $req = [System.Net.HttpWebRequest]::Create($fileUrl)
        $req.Method = 'HEAD'
        $req.Timeout = 15000
        try {
            $resp = $req.GetResponse()
            try {
                $len = $resp.ContentLength
                $cd = [string]$resp.Headers['Content-Disposition']
                $isBundle = ($cd -match '\.msixbundle\b') -or ($cd -match '\.msix\b')
                if ($isBundle -or $len -gt 10MB) {
                    if (-not $best -or $len -gt $best.SizeBytes) {
                        $best = [pscustomobject]@{
                            Version        = [string]$latest.Version
                            PackageMoniker = $latest.PackageMoniker
                            Url            = $fileUrl
                            Sha1Base64     = $digest
                            SizeBytes      = $len
                        }
                    }
                }
            } finally {
                $resp.Close()
            }
        } catch {
            continue
        }
    }

    if (-not $best) {
        throw "Could not resolve downloadable Apple Music .msixbundle URL from FE3."
    }

    return $best
}

function Expand-AppleMusicPackage {
    param(
        [Parameter(Mandatory = $true)]$Release,
        [Parameter(Mandatory = $true)][string]$DestinationDir
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $tempRoot = Join-Path $env:TEMP ('AppleMusicTrackFix-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $bundlePath = Join-Path $tempRoot 'AppleMusic.msixbundle'
    $x64MsixPath = Join-Path $tempRoot 'AppleMusic_x64.msix'

    try {
        $sizeMb = [Math]::Round($Release.SizeBytes / 1MB, 1)
        Write-Host "Downloading Apple Music $($Release.Version) ($sizeMb MB)..."
        $wc = New-Object System.Net.WebClient
        try {
            $wc.DownloadFile($Release.Url, $bundlePath)
        } finally {
            $wc.Dispose()
        }

        Write-Host "Verifying SHA-1 digest..."
        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $stream = [System.IO.File]::OpenRead($bundlePath)
            try {
                $actual = [Convert]::ToBase64String($sha1.ComputeHash($stream))
            } finally {
                $stream.Dispose()
            }
        } finally {
            $sha1.Dispose()
        }
        if ($actual -ne $Release.Sha1Base64) {
            throw "SHA-1 mismatch for downloaded bundle (expected $($Release.Sha1Base64), got $actual)."
        }

        $bundleZip = [System.IO.Compression.ZipFile]::OpenRead($bundlePath)
        try {
            $x64Entry = $bundleZip.Entries | Where-Object {
                $_.FullName -match 'x64.*\.msix$' -and $_.FullName -notmatch 'Stub'
            } | Select-Object -First 1
            if ($x64Entry) {
                Write-Host "Extracting $($x64Entry.FullName)..."
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($x64Entry, $x64MsixPath, $true)
                $extractSrc = $x64MsixPath
            } else {
                $extractSrc = $bundlePath
            }
        } finally {
            $bundleZip.Dispose()
        }

        if (Test-Path $DestinationDir) {
            Remove-Item -Path $DestinationDir -Recurse -Force
        }
        New-Item -ItemType Directory -Path $DestinationDir -Force | Out-Null

        Write-Host "Extracting package files..."
        [System.IO.Compression.ZipFile]::ExtractToDirectory($extractSrc, $DestinationDir)
    } finally {
        if (Test-Path $tempRoot) {
            Remove-Item -Path $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

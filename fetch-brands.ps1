# Add products that only appear on brand shop-all pages, and fill brand names.
$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$dataDir = Join-Path $root 'data'
$jsonPath = Join-Path $dataDir 'products.json'
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36'

function Get-Html([string]$url) {
  $tmp = [IO.Path]::GetTempFileName()
  try {
    for ($try = 1; $try -le 3; $try++) {
      $code = & curl.exe -sL --compressed --max-time 50 -A $ua -o $tmp -w "%{http_code}" $url
      if ($code -eq '200') { return [IO.File]::ReadAllText($tmp) }
      Start-Sleep -Milliseconds (400 * $try)
    }
    return $null
  } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

$worker = {
  param($url, $ua)
  function Convert-Money([string]$raw) {
    if (-not $raw) { return $null }
    $v = 0.0
    if ([double]::TryParse($raw.Replace(',', ''), [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
      return [Math]::Round($v, 2)
    }
    return $null
  }
  $tmp = [IO.Path]::GetTempFileName()
  try {
    $html = $null
    for ($try = 1; $try -le 3; $try++) {
      $code = & curl.exe -sL --compressed --max-time 50 -A $ua -o $tmp -w "%{http_code}" $url
      if ($code -eq '200') { $html = [IO.File]::ReadAllText($tmp); break }
      Start-Sleep -Milliseconds (400 * $try)
    }
    if (-not $html) { return @{ pages = 0; brand = $null; items = @() } }
    $pages = 0
    $pm = [regex]::Match($html, 'Page \d+ of (\d+)')
    if ($pm.Success) { $pages = [int]$pm.Groups[1].Value }
    elseif ($html.Contains('<product-card-wrapper')) { $pages = 1 }
    $title = [Net.WebUtility]::HtmlDecode([regex]::Match($html, '<title>([^<|]+)').Groups[1].Value).Trim()
    $items = @()
    $parts = $html -split '<product-card-wrapper'
    for ($i = 1; $i -lt $parts.Count; $i++) {
      $b = $parts[$i]
      $end = $b.IndexOf('</product-card-wrapper>')
      if ($end -gt 0) { $b = $b.Substring(0, $end) }
      $sku = [regex]::Match($b, 'data-quicklook="(\d+)"').Groups[1].Value
      if (-not $sku) { continue }
      $name = [Net.WebUtility]::HtmlDecode([regex]::Match($b, 'data-title="([^"]*)"').Groups[1].Value).Trim()
      $rel = [regex]::Match($b, 'data-quicklook-url="([^"]*)"').Groups[1].Value
      if (-not $rel) { $rel = "/p/$sku/" }
      $img = [regex]::Match($b, 'https://static\.thcdn\.com/productimg/original/[^&"\s]+').Value
      $ratingM = [regex]::Match($b, '([\d.]+) stars out of a maximum of 5')
      $reviewsM = [regex]::Match($b, 'reviews-total">\s*([\d,]+)')
      $badgeM = [regex]::Match($b, 'data-e2e="product-item-special-offer"[\s\S]{0,400}?data-track-push="([^"]*)"')
      $priceBlock = [regex]::Match($b, 'class="price[^"]*"[\s\S]{0,700}?</p>').Value
      $rrp = $null; $price = $null
      $rrpM = [regex]::Match($priceBlock, 'line-through">\s*([\d.,]+)\s*€')
      $curM = [regex]::Match($priceBlock, 'text-gray-900">\s*([\d.,]+)\s*€')
      if ($rrpM.Success) { $rrp = Convert-Money $rrpM.Groups[1].Value }
      if ($curM.Success) { $price = Convert-Money $curM.Groups[1].Value }
      if ($null -eq $price) {
        $any = [regex]::Matches($priceBlock, '([\d.,]+)\s*€')
        if ($any.Count -ge 1) { $price = Convert-Money $any[$any.Count - 1].Groups[1].Value }
      }
      $items += [pscustomobject]@{
        sku = $sku; name = $name; price = $price; rrp = $rrp; currency = 'EUR'
        badge = $(if ($badgeM.Success) { [Net.WebUtility]::HtmlDecode($badgeM.Groups[1].Value).Trim() } else { $null })
        rating = $(if ($ratingM.Success) { Convert-Money $ratingM.Groups[1].Value } else { $null })
        reviews = $(if ($reviewsM.Success) { [int]($reviewsM.Groups[1].Value.Replace(',', '')) } else { $null })
        url = "https://www.cultbeauty.com$rel"
        image = $(if ($img) { $img } else { $null })
      }
    }
    return @{ pages = $pages; brand = $title; items = $items }
  } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

Write-Host 'Loading existing catalog...'
$catalog = Get-Content -Raw -Encoding UTF8 $jsonPath | ConvertFrom-Json
$map = @{}
foreach ($p in $catalog.products) { $map[$p.sku] = $p }

Write-Host 'Reading brand index...'
$indexHtml = Get-Html 'https://www.cultbeauty.com/c/brands/'
$hrefs = [regex]::Matches($indexHtml, 'href="(/c/brands/[^"#?]+)"') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
$paths = New-Object System.Collections.Generic.List[string]
foreach ($h in $hrefs) {
  if ($h -match '^/c/brands/[^/]+/$') { $paths.Add($h + 'shop-all/') }
  elseif ($h -match '/shop-all/?$') { $paths.Add($h) }
}
$paths = @($paths | Select-Object -Unique)
Write-Host ("Brand lists: {0}" -f $paths.Count)

$pool = [runspacefactory]::CreateRunspacePool(1, 6)
$pool.Open()
$running = @()
$done = 0
$queue = New-Object System.Collections.Generic.List[object]
foreach ($path in $paths) {
  $queue.Add([pscustomobject]@{ url = "https://www.cultbeauty.com$path"; path = $path; page = 1 })
}

function Wait-Some([int]$minKeep) {
  while ($script:running.Count -gt $minKeep) {
    $finished = @($script:running | Where-Object { $_.handle.IsCompleted })
    if ($finished.Count -eq 0) { Start-Sleep -Milliseconds 200; continue }
    foreach ($task in $finished) {
      $result = $task.ps.EndInvoke($task.handle)
      $task.ps.Dispose()
      $script:done++
      $brand = $result.brand
      foreach ($item in @($result.items)) {
        if (-not $item.sku) { continue }
        if ($script:map.ContainsKey($item.sku)) {
          $ex = $script:map[$item.sku]
          if ($brand -and -not $ex.brand) {
            if ($ex.PSObject.Properties.Name -contains 'brand') { $ex.brand = $brand }
            else { $ex | Add-Member -NotePropertyName brand -NotePropertyValue $brand }
          }
          if (-not $ex.image -and $item.image) { $ex.image = $item.image }
          if (-not $ex.badge -and $item.badge) { $ex.badge = $item.badge }
        } else {
          $script:map[$item.sku] = [pscustomobject]@{
            sku = $item.sku; name = $item.name; price = $item.price; rrp = $item.rrp
            currency = 'EUR'; badge = $item.badge; rating = $item.rating; reviews = $item.reviews
            categories = @('other'); url = $item.url; image = $item.image; brand = $brand
          }
          $script:added++
        }
      }
      if ($task.page -eq 1 -and $result.pages -gt 1) {
        for ($n = 2; $n -le $result.pages; $n++) {
          $script:extra.Add([pscustomobject]@{ url = ($task.base + '?pageNumber=' + $n); path = $task.path; page = $n })
        }
      }
      if ($script:done % 40 -eq 0) { Write-Host ("done {0} added {1} extraQueued {2}" -f $script:done, $script:added, $script:extra.Count) }
    }
    $script:running = @($script:running | Where-Object { -not $_.handle.IsCompleted })
  }
}

$added = 0
$extra = New-Object System.Collections.Generic.List[object]
foreach ($item in $queue) {
  $ps = [powershell]::Create()
  $ps.RunspacePool = $pool
  [void]$ps.AddScript($worker).AddArgument($item.url).AddArgument($ua)
  $handle = $ps.BeginInvoke()
  $running += [pscustomobject]@{ ps = $ps; handle = $handle; page = 1; base = ($item.url.TrimEnd('/').TrimEnd('?') -replace '\?pageNumber=\d+$',''); path = $item.path }
  # base should be the shop-all url without query
  $running[-1].base = $item.url
  Wait-Some 8
}
Wait-Some 0
Write-Host ("Page 1 done. Extra pages: {0}. New products so far: {1}" -f $extra.Count, $added)

foreach ($item in $extra) {
  $ps = [powershell]::Create()
  $ps.RunspacePool = $pool
  [void]$ps.AddScript($worker).AddArgument($item.url).AddArgument($ua)
  $handle = $ps.BeginInvoke()
  $running += [pscustomobject]@{ ps = $ps; handle = $handle; page = $item.page; base = $item.url; path = $item.path }
  Wait-Some 8
}
Wait-Some 0
$pool.Close(); $pool.Dispose()

$products = @($map.Values | Sort-Object name, sku)
$catalog.products = $products
$catalog.count = $products.Count
$catalog.fetchedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
$cats = @($catalog.categories)
if (-not ($cats | Where-Object { $_.id -eq 'other' })) {
  $cats += [pscustomobject]@{ id = 'other'; name = '其他' }
  $catalog.categories = $cats
}
$missing = @($products | Where-Object { $null -eq $_.price }).Count
Write-Host ("Unique {0}  added {1}  missing price {2}" -f $products.Count, $added, $missing)
$json = $catalog | ConvertTo-Json -Depth 6 -Compress
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText((Join-Path $dataDir 'products.js'), "window.CATALOG = $json;", [Text.UTF8Encoding]::new($false))
Write-Host ("Wrote {0} ({1:N1} MB)" -f $jsonPath, ((Get-Item $jsonPath).Length / 1MB))

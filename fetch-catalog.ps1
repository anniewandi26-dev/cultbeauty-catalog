# Pull Cult Beauty shop-all listings (name, EUR price, RRP) into data/products.json
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$dataDir = Join-Path $root 'data'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null

$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36'

$departments = @(
  @{ id = 'skincare';  name = '护肤';     path = '/c/skin-care/shop-all/' },
  @{ id = 'makeup';    name = '彩妆';     path = '/c/make-up/shop-all/' },
  @{ id = 'fragrance'; name = '香氛';     path = '/c/fragrance/shop-all/' },
  @{ id = 'haircare';  name = '护发';     path = '/c/hair-care/shop-all/' },
  @{ id = 'body';      name = '身体护理'; path = '/c/body-wellbeing/shop-all/' },
  @{ id = 'new';       name = '新品';     path = '/c/whats-new/shop-all/' },
  @{ id = 'sale';      name = '折扣';     path = '/c/sale/shop-all/' },
  @{ id = 'conscious'; name = '清洁美妆'; path = '/c/cult-conscious-products/shop-all/' },
  @{ id = 'christmas'; name = '节日礼盒'; path = '/c/christmas/shop-all/' }
)

function Get-Html([string]$url) {
  $tmp = [IO.Path]::GetTempFileName()
  try {
    for ($try = 1; $try -le 3; $try++) {
      $code = & curl.exe -sL --compressed --max-time 50 -A $ua -o $tmp -w "%{http_code}" $url
      if ($code -eq '200') {
        return [IO.File]::ReadAllText($tmp)
      }
      Start-Sleep -Milliseconds (400 * $try)
    }
    return $null
  } finally {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  }
}

function Convert-Money([string]$raw) {
  if (-not $raw) { return $null }
  $n = $raw.Replace(',', '')
  $v = 0.0
  if ([double]::TryParse($n, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
    return [Math]::Round($v, 2)
  }
  return $null
}

function Parse-Cards([string]$html, [string]$categoryId) {
  $list = New-Object System.Collections.Generic.List[object]
  if (-not $html) { return $list }
  $parts = $html -split '<product-card-wrapper'
  for ($i = 1; $i -lt $parts.Count; $i++) {
    $b = $parts[$i]
    $end = $b.IndexOf('</product-card-wrapper>')
    if ($end -gt 0) { $b = $b.Substring(0, $end) }
    elseif ($b.Length -gt 25000) { $b = $b.Substring(0, 25000) }

    $sku = [regex]::Match($b, 'data-quicklook="(\d+)"').Groups[1].Value
    if (-not $sku) { continue }
    $title = [Net.WebUtility]::HtmlDecode([regex]::Match($b, 'data-title="([^"]*)"').Groups[1].Value).Trim()
    $rel = [regex]::Match($b, 'data-quicklook-url="([^"]*)"').Groups[1].Value
    if (-not $rel) { $rel = "/p/$sku/" }
    $img = [regex]::Match($b, 'https://static\.thcdn\.com/productimg/original/[^&"\s]+').Value
    $ratingM = [regex]::Match($b, '([\d.]+) stars out of a maximum of 5')
    $reviewsM = [regex]::Match($b, 'reviews-total">\s*([\d,]+)')
    $badgeM = [regex]::Match($b, 'data-e2e="product-item-special-offer"[\s\S]{0,400}?data-track-push="([^"]*)"')
    $priceBlock = [regex]::Match($b, 'class="price[^"]*"[\s\S]{0,700}?</p>').Value
    $rrp = $null
    $price = $null
    $rrpM = [regex]::Match($priceBlock, 'line-through">\s*([\d.,]+)\s*€')
    $curM = [regex]::Match($priceBlock, 'text-gray-900">\s*([\d.,]+)\s*€')
    if ($rrpM.Success) { $rrp = Convert-Money $rrpM.Groups[1].Value }
    if ($curM.Success) { $price = Convert-Money $curM.Groups[1].Value }
    if ($null -eq $price) {
      $any = [regex]::Matches($priceBlock, '([\d.,]+)\s*€')
      if ($any.Count -ge 1) { $price = Convert-Money $any[$any.Count - 1].Groups[1].Value }
    }
    $rating = $null
    if ($ratingM.Success) { $rating = Convert-Money $ratingM.Groups[1].Value }
    $reviews = $null
    if ($reviewsM.Success) { $reviews = [int]($reviewsM.Groups[1].Value.Replace(',', '')) }

    $list.Add([pscustomobject]@{
      sku        = $sku
      name       = $title
      price      = $price
      rrp        = $rrp
      currency   = 'EUR'
      badge      = $(if ($badgeM.Success) { [Net.WebUtility]::HtmlDecode($badgeM.Groups[1].Value).Trim() } else { $null })
      rating     = $rating
      reviews    = $reviews
      categories = @($categoryId)
      url        = "https://www.cultbeauty.com$rel"
      image      = $(if ($img) { $img } else { $null })
    })
  }
  return $list
}

function Get-PageCount([string]$html) {
  $m = [regex]::Match($html, 'Page 1 of (\d+)')
  if ($m.Success) { return [int]$m.Groups[1].Value }
  if ($html -and $html.Contains('<product-card-wrapper')) { return 1 }
  return 0
}

Write-Host 'Reading department page counts...'
$jobs = @()
foreach ($dept in $departments) {
  $url = "https://www.cultbeauty.com$($dept.path)"
  $html = Get-Html $url
  $pages = Get-PageCount $html
  $cards = @(Parse-Cards $html $dept.id)
  Write-Host ("{0} pages={1} firstPage={2}" -f $dept.id, $pages, $cards.Count)
  $jobs += [pscustomobject]@{ dept = $dept; pages = $pages; first = $cards }
}

$queue = New-Object System.Collections.Generic.List[object]
foreach ($job in $jobs) {
  for ($p = 2; $p -le $job.pages; $p++) {
    $queue.Add([pscustomobject]@{
      id  = $job.dept.id
      url = "https://www.cultbeauty.com$($job.dept.path)?pageNumber=$p"
    })
  }
}
Write-Host ("Queued {0} extra pages" -f $queue.Count)

$all = New-Object System.Collections.Generic.List[object]
foreach ($job in $jobs) {
  foreach ($item in $job.first) { $all.Add($item) }
}

$worker = {
  param($url, $categoryId, $ua)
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
      if ($code -eq '200') {
        $html = [IO.File]::ReadAllText($tmp)
        break
      }
      Start-Sleep -Milliseconds (500 * $try)
    }
    if (-not $html) { return @() }
    $list = @()
    $parts = $html -split '<product-card-wrapper'
    for ($i = 1; $i -lt $parts.Count; $i++) {
      $b = $parts[$i]
      $end = $b.IndexOf('</product-card-wrapper>')
      if ($end -gt 0) { $b = $b.Substring(0, $end) }
      elseif ($b.Length -gt 25000) { $b = $b.Substring(0, 25000) }
      $sku = [regex]::Match($b, 'data-quicklook="(\d+)"').Groups[1].Value
      if (-not $sku) { continue }
      $title = [Net.WebUtility]::HtmlDecode([regex]::Match($b, 'data-title="([^"]*)"').Groups[1].Value).Trim()
      $rel = [regex]::Match($b, 'data-quicklook-url="([^"]*)"').Groups[1].Value
      if (-not $rel) { $rel = "/p/$sku/" }
      $img = [regex]::Match($b, 'https://static\.thcdn\.com/productimg/original/[^&"\s]+').Value
      $ratingM = [regex]::Match($b, '([\d.]+) stars out of a maximum of 5')
      $reviewsM = [regex]::Match($b, 'reviews-total">\s*([\d,]+)')
      $badgeM = [regex]::Match($b, 'data-e2e="product-item-special-offer"[\s\S]{0,400}?data-track-push="([^"]*)"')
      $priceBlock = [regex]::Match($b, 'class="price[^"]*"[\s\S]{0,700}?</p>').Value
      $rrp = $null
      $price = $null
      $rrpM = [regex]::Match($priceBlock, 'line-through">\s*([\d.,]+)\s*€')
      $curM = [regex]::Match($priceBlock, 'text-gray-900">\s*([\d.,]+)\s*€')
      if ($rrpM.Success) { $rrp = Convert-Money $rrpM.Groups[1].Value }
      if ($curM.Success) { $price = Convert-Money $curM.Groups[1].Value }
      if ($null -eq $price) {
        $any = [regex]::Matches($priceBlock, '([\d.,]+)\s*€')
        if ($any.Count -ge 1) { $price = Convert-Money $any[$any.Count - 1].Groups[1].Value }
      }
      $rating = $null
      if ($ratingM.Success) { $rating = Convert-Money $ratingM.Groups[1].Value }
      $reviews = $null
      if ($reviewsM.Success) { $reviews = [int]($reviewsM.Groups[1].Value.Replace(',', '')) }
      $list += [pscustomobject]@{
        sku        = $sku
        name       = $title
        price      = $price
        rrp        = $rrp
        currency   = 'EUR'
        badge      = $(if ($badgeM.Success) { [Net.WebUtility]::HtmlDecode($badgeM.Groups[1].Value).Trim() } else { $null })
        rating     = $rating
        reviews    = $reviews
        categories = @($categoryId)
        url        = "https://www.cultbeauty.com$rel"
        image      = $(if ($img) { $img } else { $null })
      }
    }
    return $list
  } finally {
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  }
}

$pool = [runspacefactory]::CreateRunspacePool(1, 6)
$pool.Open()
$running = @()
$done = 0
$total = $queue.Count

function Wait-Some([int]$minKeep) {
  while ($script:running.Count -gt $minKeep) {
    $finished = @($script:running | Where-Object { $_.handle.IsCompleted })
    if ($finished.Count -eq 0) {
      Start-Sleep -Milliseconds 200
      continue
    }
    foreach ($task in $finished) {
      $rows = $task.ps.EndInvoke($task.handle)
      $task.ps.Dispose()
      foreach ($row in $rows) { $script:all.Add($row) }
      $script:done++
      if ($script:done % 25 -eq 0 -or $script:done -eq $script:total) {
        Write-Host ("pages {0}/{1}  rows {2}" -f $script:done, $script:total, $script:all.Count)
      }
    }
    $script:running = @($script:running | Where-Object { -not $_.handle.IsCompleted })
  }
}

foreach ($item in $queue) {
  $ps = [powershell]::Create()
  $ps.RunspacePool = $pool
  [void]$ps.AddScript($worker).AddArgument($item.url).AddArgument($item.id).AddArgument($ua)
  $handle = $ps.BeginInvoke()
  $running += [pscustomobject]@{ ps = $ps; handle = $handle }
  Wait-Some 8
}
Wait-Some 0
$pool.Close()
$pool.Dispose()

Write-Host ("Raw rows {0}" -f $all.Count)

$map = @{}
foreach ($row in $all) {
  if (-not $row.sku) { continue }
  if ($map.ContainsKey($row.sku)) {
    $ex = $map[$row.sku]
    foreach ($c in @($row.categories)) {
      if ($ex.categories -notcontains $c) { $ex.categories += $c }
    }
    if ($null -eq $ex.price -and $null -ne $row.price) { $ex.price = $row.price }
    if ($null -eq $ex.rrp -and $null -ne $row.rrp) { $ex.rrp = $row.rrp }
    if (-not $ex.badge -and $row.badge) { $ex.badge = $row.badge }
    if ($null -eq $ex.rating -and $null -ne $row.rating) { $ex.rating = $row.rating }
    if ($null -eq $ex.reviews -and $null -ne $row.reviews) { $ex.reviews = $row.reviews }
    if (-not $ex.image -and $row.image) { $ex.image = $row.image }
    if (-not $ex.name -and $row.name) { $ex.name = $row.name }
  } else {
    $map[$row.sku] = [pscustomobject]@{
      sku        = $row.sku
      name       = $row.name
      price      = $row.price
      rrp        = $row.rrp
      currency   = 'EUR'
      badge      = $row.badge
      rating     = $row.rating
      reviews    = $row.reviews
      categories = @($row.categories)
      url        = $row.url
      image      = $row.image
    }
  }
}

$products = @($map.Values | Sort-Object name, sku)
$missingPrice = @($products | Where-Object { $null -eq $_.price }).Count
Write-Host ("Unique {0}  missing price {1}" -f $products.Count, $missingPrice)

$catalog = [pscustomobject]@{
  source    = 'https://www.cultbeauty.com/'
  currency  = 'EUR'
  fetchedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
  note      = 'Listed products and prices from Cult Beauty shop-all pages. Price is the current EUR price shown on the listing; rrp is the crossed-out recommended price when the site shows one.'
  count     = $products.Count
  categories = @(
    $departments | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name } }
  )
  products  = $products
}

$jsonPath = Join-Path $dataDir 'products.json'
$jsPath = Join-Path $dataDir 'products.js'
$json = $catalog | ConvertTo-Json -Depth 6 -Compress
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText($jsPath, "window.CATALOG = $json;", [Text.UTF8Encoding]::new($false))
Write-Host ("Wrote {0} ({1:N1} MB)" -f $jsonPath, ((Get-Item $jsonPath).Length / 1MB))

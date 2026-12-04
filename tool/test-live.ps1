param([string]$PdfFileId)
$ErrorActionPreference='Stop'
$sessionPath=Join-Path $env:LOCALAPPDATA 'ZyYouxueApiTest\sxz-jiashu.credential.xml'
$credential=Import-Clixml -LiteralPath $sessionPath
try {
    $env:JIASHU_LIVE_SESSION=$credential.GetNetworkCredential().Password
    if ($PdfFileId) {
        $env:JIASHU_PDF_TEST_ID=$PdfFileId
        flutter test test/live_pdf_test.dart
    } else {
        flutter test test/live_account_test.dart
    }
    if($LASTEXITCODE -ne 0){throw 'Live integration test failed; see sanitized test output'}
} finally {
    Remove-Item Env:\JIASHU_LIVE_SESSION -ErrorAction SilentlyContinue
    if ($PdfFileId) { Remove-Item Env:\JIASHU_PDF_TEST_ID -ErrorAction SilentlyContinue }
    $credential.Password.Dispose()
}

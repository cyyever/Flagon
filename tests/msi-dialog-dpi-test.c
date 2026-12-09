/* Exercise real MSI preview windows without installing any package. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <msi.h>
#include <msiquery.h>
#include <propidl.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

static unsigned int failures;
static HWND dialog_window;

static BOOL api_ok(UINT status, const char *operation)
{
    if (status == ERROR_SUCCESS) return TRUE;
    printf("FAIL %s: %u\n", operation, status);
    ++failures;
    return FALSE;
}

static BOOL query(MSIHANDLE db, const char *sql)
{
    MSIHANDLE view = 0;
    if (!api_ok(MsiDatabaseOpenViewA(db, sql, &view), sql)) return FALSE;
    BOOL result = api_ok(MsiViewExecute(view, 0), sql);
    MsiViewClose(view);
    MsiCloseHandle(view);
    return result;
}

static BOOL create_summary(MSIHANDLE db)
{
    MSIHANDLE summary = 0;
    if (!api_ok(MsiGetSummaryInformationW(db, NULL, 3, &summary), "MsiGetSummaryInformation")) return FALSE;
    BOOL result = api_ok(MsiSummaryInfoSetPropertyW(summary, PIDSI_TEMPLATE, VT_LPSTR, 0, NULL, L";1033"),
                        "summary template") &&
                  api_ok(MsiSummaryInfoSetPropertyW(summary, PIDSI_REVNUMBER, VT_LPSTR, 0, NULL,
                                                    L"{9198E899-EF41-4402-A712-B5380A097E81}"),
                        "summary package code") &&
                  api_ok(MsiSummaryInfoSetPropertyW(summary, PIDSI_PAGECOUNT, VT_I4, 200, NULL, NULL),
                        "summary installer version") &&
                  api_ok(MsiSummaryInfoPersist(summary), "MsiSummaryInfoPersist");
    MsiCloseHandle(summary);
    return result;
}

static void check_dimension(const char *name, LONG actual, LONG expected)
{
    BOOL pass = labs(actual - expected) <= 1;
    printf("%s %s actual=%ld expected=%ld tolerance=1\n", pass ? "PASS" : "FAIL",
           name, (long)actual, (long)expected);
    failures += !pass;
}

static BOOL check_font_fixture(UINT dpi, LONG expected_height)
{
    LOGFONTW lf = {0};
    TEXTMETRICW tm = {0};
    WCHAR face[LF_FACESIZE] = {0};
    HDC dc = GetDC(NULL);
    if (!dc) { puts("FAIL fixture font DC"); ++failures; return FALSE; }
    lf.lfHeight = MulDiv(12, dpi, 72);
    lf.lfOutPrecision = OUT_TT_ONLY_PRECIS;
    lstrcpyW(lf.lfFaceName, L"MS Sans Serif");
    HFONT font = CreateFontIndirectW(&lf);
    HGDIOBJ previous = font ? SelectObject(dc, font) : NULL;
    BOOL measured = previous && GetTextMetricsW(dc, &tm);
    if (measured) GetTextFaceW(dc, LF_FACESIZE, face);
    BOOL pass = measured && (tm.tmPitchAndFamily & TMPF_TRUETYPE) &&
                tm.tmHeight == expected_height && labs(tm.tmHeight - lf.lfHeight) <= 1;
    printf("%s font fixture dpi=%u requested=%ld face=%ls height=%ld expected=%ld ascent=%ld descent=%ld truetype=%u\n",
           pass ? "PASS" : "FAIL", dpi, (long)lf.lfHeight, face, (long)tm.tmHeight,
           (long)expected_height, (long)tm.tmAscent, (long)tm.tmDescent,
           !!(tm.tmPitchAndFamily & TMPF_TRUETYPE));
    if (previous) SelectObject(dc, previous);
    if (font) DeleteObject(font);
    ReleaseDC(NULL, dc);
    failures += !pass;
    return pass;
}

static BOOL CALLBACK find_dialog(HWND hwnd, LPARAM unused)
{
    WCHAR name[128];
    DWORD pid;
    (void)unused;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != GetCurrentProcessId()) return TRUE;
    GetWindowTextW(hwnd, name, 128);
    if (!wcscmp(name, L"Flagon MSI DPI regression")) dialog_window = hwnd;
    return TRUE;
}

int wmain(int argc, WCHAR **argv)
{
    static const char *tables[] = {
        "CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) LOCALIZABLE PRIMARY KEY `Property`)",
        "INSERT INTO `Property` (`Property`,`Value`) VALUES ('DefaultUIFont','TestFont')",
        "CREATE TABLE `TextStyle` (`TextStyle` CHAR(72) NOT NULL, `FaceName` CHAR(32) NOT NULL, `Size` SHORT NOT NULL, `Color` LONG, `StyleBits` SHORT PRIMARY KEY `TextStyle`)",
        "INSERT INTO `TextStyle` (`TextStyle`,`FaceName`,`Size`,`Color`,`StyleBits`) VALUES ('TestFont','Tahoma',9,0,0)",
        "CREATE TABLE `Dialog` (`Dialog` CHAR(72) NOT NULL, `HCentering` SHORT NOT NULL, `VCentering` SHORT NOT NULL, `Width` SHORT NOT NULL, `Height` SHORT NOT NULL, `Attributes` LONG, `Title` CHAR(128) LOCALIZABLE, `Control_First` CHAR(50) NOT NULL, `Control_Default` CHAR(50), `Control_Cancel` CHAR(50) PRIMARY KEY `Dialog`)",
        "INSERT INTO `Dialog` (`Dialog`,`HCentering`,`VCentering`,`Width`,`Height`,`Attributes`,`Title`,`Control_First`) VALUES ('Layout',50,50,370,270,1,'Flagon MSI DPI regression','Label')",
        "CREATE TABLE `Control` (`Dialog_` CHAR(72) NOT NULL, `Control` CHAR(50) NOT NULL, `Type` CHAR(20) NOT NULL, `X` SHORT NOT NULL, `Y` SHORT NOT NULL, `Width` SHORT NOT NULL, `Height` SHORT NOT NULL, `Attributes` LONG, `Property` CHAR(50), `Text` CHAR(0) LOCALIZABLE, `Control_Next` CHAR(50), `Help` CHAR(255) LOCALIZABLE PRIMARY KEY `Dialog_`,`Control`)",
        "INSERT INTO `Control` (`Dialog_`,`Control`,`Type`,`X`,`Y`,`Width`,`Height`,`Attributes`,`Text`) VALUES ('Layout','Label','Text',12,18,120,24,3,'Scalable MSI layout')"
    };
    /* Fixed geometry for the bundled scalable font, independently measured at
     * 16/32/47 pixels. A positive lfHeight requests a cell height; integer ppem
     * and ascent/descent rounding make Arial's 48-pixel request measure 47.
     * Keep explicit expectations so a font change fails visibly instead of
     * silently changing the geometry oracle to match the implementation. */
    static const struct { UINT dpi; LONG font_height, width, height, x, y, control_width, control_height; } expected[] = {
        {96, 16, 493, 360, 16, 24, 160, 32},
        {192, 32, 987, 720, 32, 48, 320, 64},
        {288, 47, 1449, 1058, 47, 71, 470, 94}
    };
    WCHAR directory[MAX_PATH], path[MAX_PATH] = {0};
    MSIHANDLE db = 0, preview = 0;
    UINT dpi = argc == 2 ? wcstoul(argv[1], NULL, 10) : 0;
    unsigned int selected;
    for (selected = 0; selected < ARRAYSIZE(expected); ++selected)
        if (expected[selected].dpi == dpi) break;
    if (selected == ARRAYSIZE(expected)) { puts("Expected DPI argument: 96, 192, or 288"); return 2; }
    if (!SetProcessDPIAware() || GetDpiForSystem() != dpi)
    {
        printf("FAIL requested DPI=%u actual=%u; run in a correctly configured private prefix\n", dpi, GetDpiForSystem());
        return 1;
    }
    if (!check_font_fixture(dpi, expected[selected].font_height)) goto done;
    if (!GetTempPathW(MAX_PATH, directory) || !GetTempFileNameW(directory, L"dpi", 0, path)) return 1;
    DeleteFileW(path);
    if (!api_ok(MsiOpenDatabaseW(path, MSIDBOPEN_CREATE, &db), "MsiOpenDatabase(create)")) goto done;
    if (!create_summary(db)) goto done;
    for (unsigned int i = 0; i < ARRAYSIZE(tables); ++i)
        if (!query(db, tables[i])) goto done;
    if (!api_ok(MsiDatabaseCommit(db), "MsiDatabaseCommit")) goto done;
    if (!api_ok(MsiEnableUIPreview(db, &preview), "MsiEnableUIPreview")) goto done;
    if (!api_ok(MsiPreviewDialogW(preview, L"Layout"), "MsiPreviewDialog")) goto done;
    EnumThreadWindows(GetCurrentThreadId(), find_dialog, 0);
    if (!dialog_window) { puts("FAIL preview window not found"); ++failures; goto done; }
    if (GetDpiForWindow(dialog_window) != dpi) { puts("FAIL preview window has wrong DPI"); ++failures; }
    RECT rect;
    GetClientRect(dialog_window, &rect);
    check_dimension("dialog client width", rect.right, expected[selected].width);
    check_dimension("dialog client height", rect.bottom, expected[selected].height);
    HWND label = FindWindowExW(dialog_window, NULL, L"Static", L"Scalable MSI layout");
    if (!label) { puts("FAIL preview label not found"); ++failures; goto done; }
    GetWindowRect(label, &rect);
    MapWindowPoints(NULL, dialog_window, (POINT *)&rect, 2);
    check_dimension("control x", rect.left, expected[selected].x);
    check_dimension("control y", rect.top, expected[selected].y);
    check_dimension("control width", rect.right - rect.left, expected[selected].control_width);
    check_dimension("control height", rect.bottom - rect.top, expected[selected].control_height);
done:
    if (preview)
    {
        api_ok(MsiPreviewDialogW(preview, NULL), "MsiPreviewDialog(close own window)");
        MsiCloseHandle(preview);
    }
    if (dialog_window && IsWindow(dialog_window)) { puts("FAIL preview window survived cleanup"); ++failures; }
    if (db) MsiCloseHandle(db);
    if (path[0]) DeleteFileW(path);
    printf("MSI_LAYOUT_RESULT dpi=%u failures=%u\n", dpi, failures);
    return !!failures;
}

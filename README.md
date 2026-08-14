# WFM Digital Cards

Statický systém digitálnych NFC vizitiek pre realitných maklérov WFM Reality.

## Architektúra

- `config/company.json` - spoločná firemná konfigurácia, farby a sociálne siete.
- `config/deployment.json` - URL nastavenia pre Netlify a GitHub Pages.
- `data/brokers/*.json` - zdroj pravdy pre každého makléra.
- `data/status/*.json` - stav posledného generovania konkrétneho makléra.
- `assets/brokers/<slug>/photo.jpg` - profilová fotografia makléra.
- `assets/branding/logo.png` - spoločné logo WFM Reality.
- `assets/branding/background.png` - spoločné pozadie vizitiek.
- `src/broker-template.html` - spoločná HTML šablóna vizitky.
- `src/index-template.html` - spoločná HTML šablóna koreňovej stránky.
- `src/styles.css` - spoločný dizajn.
- `scripts/generate-vcf.mjs` - spoločný VCF generátor.
- `scripts/generate-qr.mjs` - spoločný QR generátor.
- `dist/` - výsledok buildu pripravený na hosting.

Kontaktné údaje sa nemenia ručne v HTML, VCF ani QR. Zdrojom pravdy je JSON makléra.

## Bežné použitie cez Windows aplikáciu

Spustite:

```cmd
Spustit-WFM-Generator.cmd
```

Spúšťač je pripravený na dvojklik vo Windows. Nastaví kódovanie konzoly na UTF-8, spustí Windows PowerShell v režime `-STA` a zachová návratový kód skriptu. Samotný súbor `tools/WFM-Card-Generator.ps1` je uložený ako UTF-8 with BOM, aby Windows PowerShell 5.1 zobrazoval slovenské texty bez mojibake. Aplikácia beží ako bežný používateľ, nevyžaduje správcu a zapisuje logy do `logs/`.

### Jeden maklér

Postup:

1. kliknite na `Vybrať priečinok makléra`,
2. vyberte presne jeden vstupný priečinok,
3. aplikácia makléra automaticky načíta a zobrazí VCF, fotografiu, slug a verejnú URL,
4. upravte načítané údaje vo formulári,
5. kliknite na `Vygenerovať lokálne`,
6. lokálny náhľad otvárajte cez `Otvoriť lokálny náhľad`,
7. publikovanie spúšťajte samostatne cez `Vygenerovať a publikovať`.

Tlačidlá generovania sú deaktivované, kým nie je načítaný platný priečinok, VCF, fotografia a povinné kontaktné údaje.

Publikovanie z GUI nevyžaduje ručné prepnutie lokálnej vetvy na `main`. Tlačidlo `Vygenerovať a publikovať` najprv dokončí lokálne generovanie vybraného makléra, potom vytvorí dočasný izolovaný Git worktree z aktuálneho `origin/main`, skopíruje iba kanonické súbory daného makléra, spustí validáciu/test/build, vytvorí publikačný PR, počká na checks, zlúči PR a overí produkčnú GitHub Pages URL. Pôvodná vetva, index a lokálne staged súbory zostávajú nedotknuté.

### Viac maklérov

Hromadné spracovanie používa rovnaké izolované publikačné jadro ako jeden maklér. Vytvára jeden dočasný worktree z `origin/main`, jednu publish vetvu, jeden commit, jeden PR, jeden merge a jeden GitHub Pages deploy.

Postup:

1. Každý maklér má samostatný priečinok.
2. Všetky priečinky vložte do jedného nadradeného priečinka, napríklad `Makléri`.
3. Kliknite na `Vybrať priečinok s maklérmi`.
4. Kliknite na `Skontrolovať všetkých`.
5. Skontrolujte tabuľku `NEW` / `UPDATE` / `SKIP` / `ERROR`.
6. Kliknite na `Vygenerovať a publikovať všetkých pripravených`.
7. Potvrďte jeden spoločný batch.
8. Počkajte na `PASS`.

Klasifikácia:

- `PUBLISHED_UP_TO_DATE` - maklér existuje v `origin/main`, kanonické dáta sú rovnaké a verejné súbory sú dostupné; automaticky sa preskočí.
- `NOT_PUBLISHED` - nový maklér pripravený na publikovanie.
- `PUBLISHED_OUTDATED` - existujúci maklér má zmenu v kontaktoch, sociálnych sieťach, fotografii alebo `photoPosition`.
- `PUBLISHED_BROKEN` - dáta existujú v Gite, ale verejná vizitka alebo súbor nie je dostupný.
- `INVALID` - vstupný priečinok má chybu, napríklad chýba VCF/fotografia, má duplicitný slug, duplicitný e-mail alebo neplatný kontakt.

Ak je v batchi aspoň jeden `INVALID`, predvolený režim nepublikuje nič. Checkbox `Preskočiť chybné priečinky a pokračovať` je predvolene vypnutý; po zapnutí sa publikujú iba validní pripravení makléri.

Batch commit používa dynamický allowlist. Pre každý publikovaný slug smú byť v commite iba:

```text
data/brokers/<slug>.json
data/status/<slug>.json
assets/brokers/<slug>/photo.jpg
```

Zdrojové priečinky, `dist/`, `logs/`, `work/`, `node_modules/` ani lokálny priečinok `Makléri/` sa necommitujú.

Automatický režim:

```powershell
.\tools\WFM-Card-Generator.ps1 -BrokerFolder "C:\cesta\Maklér" -Generate -Publish -Silent
```

Automatický batch režim:

```powershell
.\tools\WFM-Card-Generator.ps1 -BatchFolder "C:\cesta\Makléri" -Publish -Silent
```

Exit code `0` znamená PASS. Nenulový exit code znamená FAIL.

Podporované prostredie pre Windows generátor:

- Windows PowerShell 5.1,
- PowerShell 7,
- Node.js a npm v `PATH`,
- Git v `PATH`,
- GitHub CLI iba pri publikovaní.

## Vstupný priečinok nového makléra

Používateľ vždy vyberá iba jeden konkrétny priečinok. Systém nikdy automaticky neimportuje všetky priečinky v koreňovom adresári.

Priečinok musí obsahovať:

- presne jeden `.vcf` súbor,
- presne jednu fotografiu `.jpg`, `.jpeg` alebo `.png`.

Voliteľne môže obsahovať `broker.json`, ktorý prepíše údaje načítané z VCF.

Ak `broker.json` neobsahuje `photoPosition`, import spustí lokálne automatické centrovanie tváre a uloží navrhnutú hodnotu. Ak `broker.json` obsahuje ručnú hodnotu `photoPosition` alebo `photoPositionMode: "manual"`, ručný výrez má vždy prednosť a automatika ho neprepíše bez vedomej akcie používateľa.

Príklad:

```text
Kristián Vraniak/
├── fotografia.png
└── kontakt.vcf
```

Import cez CLI:

```powershell
npm run import-broker -- --folder "C:\cesta\Kristián Vraniak"
```

Import spracuje iba uvedený priečinok. Produkčný build potom vygeneruje všetkých už registrovaných aktívnych maklérov z `data/brokers/`.

## Kanonické úložisko

Po úspešnom importe sa údaje skopírujú do:

- `data/brokers/<slug>.json`
- `assets/brokers/<slug>/photo.jpg`
- `data/status/<slug>.json`

Zdrojový priečinok potom už nie je potrebný na ďalší build. Môžete ho ponechať, presunúť do archívu alebo odstrániť. Aplikácia ho nemaže automaticky.

## Inštalácia

```powershell
npm ci
```

## Lokálny build a testovanie

```powershell
npm run validate
npm run build:netlify
npm test
npm run serve
```

Lokálny náhľad nikdy neotvára súbory cez `file://`. Používa HTTP server:

```powershell
npm run build:github-pages
npm run serve
```

Pre GitHub Pages build server číta `dist/manifest.json`, odstráni `basePath` a mapuje napríklad:

`http://127.0.0.1:4173/wfm-digital-cards/jakub-svec/`

na:

`dist/jakub-svec/index.html`

Port je predvolene `4173`. Ak je obsadený, ukončite predchádzajúci lokálny server alebo nastavte inú hodnotu cez premennú `PORT`. Windows aplikácia ukončuje iba server, ktorý sama spustila.

## Deployment premenné

Build podporuje:

- `SITE_URL`
- `BASE_PATH`

Netlify:

```powershell
$env:SITE_URL="https://wfm-digital-cards.netlify.app"
$env:BASE_PATH=""
npm run build:netlify
```

GitHub Pages:

```powershell
$env:SITE_URL="https://kvraniak29-blip.github.io/wfm-digital-cards"
$env:BASE_PATH="/wfm-digital-cards"
npm run build:github-pages
```

## Netlify deployment

Projekt používa bezplatný statický build:

- Build command: `npm run build:netlify`
- Publish directory: `dist`
- Site ID: `6103c4f1-b7ba-428c-93c5-ae947cbd9232`

Platené Netlify funkcie, doplnky, plán ani platobná karta sa nesmú aktivovať.

Produkčný deploy:

```powershell
netlify deploy --prod --dir=dist --site 6103c4f1-b7ba-428c-93c5-ae947cbd9232 --message "Deploy WFM digital cards"
```

## GitHub Pages deployment

Workflow je v `.github/workflows/deploy-pages.yml`.

Po pushi do `main` workflow:

1. nainštaluje závislosti cez `npm ci`,
2. spustí testy,
3. spustí `npm run build:github-pages`,
4. spustí Windows PowerShell 5.1 smoke test generátora,
5. nasadí `dist/` cez GitHub Pages.

Ak publikovanie z Windows aplikácie zlyhá, skontrolujte:

- posledný log v `logs/WFM-Generator-*.log`,
- či je GitHub CLI prihlásené (`gh auth status`),
- či má používateľ právo vytvárať PR a merge do repozitára,
- či workflow GitHub Pages skončil úspechom.

Windows regresné testy kontrolujú aj formulárovú validáciu v PowerShell 5.1. Prázdny zoznam chýb sa musí spracovať ako pole s `Count = 0`, nie ako `$null`, inak sa pri `Set-StrictMode -Version Latest` zobrazí chyba typu `property 'Count' cannot be found`. Načítanie fotografie v GUI používa kópiu v pamäti, aby `PictureBox` nedržal pôvodný súbor zamknutý.

Generovanie z GUI beží v samostatnom child procese `powershell.exe`, nie cez `BackgroundWorker`. GUI proces zostáva vo WinForms vlákne, sleduje child proces cez `System.Windows.Forms.Timer` a výsledok číta z dočasného `ResultFile` JSON. Tento model zabraňuje runspace chybe `There is no Runspace available to run scripts in this thread`.

## Prepnutie hostingu

Hosting sa prepína iba cez `SITE_URL` a `BASE_PATH`, nie úpravou šablón.

Netlify URL Jakuba:

`https://wfm-digital-cards.netlify.app/jakub-svec/`

GitHub Pages URL Jakuba:

`https://kvraniak29-blip.github.io/wfm-digital-cards/jakub-svec/`

QR kód sa vždy generuje podľa aktuálneho buildu.

## Pridanie ďalšieho makléra bez aplikácie

Minimálny postup:

1. priprav JSON podľa vzoru,
2. priprav fotografiu,
3. spusti add-broker,
4. spusti build a testy.

Príkaz:

```powershell
npm run add-broker -- --config data/new-broker.json --photo C:\cesta\photo.jpg
npm run build
npm test
```

Príklad JSON:

```json
{
  "active": true,
  "slug": "jan-novak",
  "firstName": "Ján",
  "lastName": "Novák",
  "displayName": "Ján Novák",
  "title": "Realitný maklér",
  "company": "WFM Reality",
  "phoneDisplay": "+421 900 000 000",
  "phoneE164": "+421900000000",
  "email": "jan.novak@wfmreality.sk",
  "website": "https://www.wfmreality.sk/",
  "whatsapp": "https://wa.me/421900000000",
  "photo": "assets/brokers/jan-novak/photo.jpg",
  "social": {
    "facebook": null,
    "instagram": null
  }
}
```

Ak je sociálna sieť `null`, použije sa firemný profil z `company.json`.

## Výmena fotografie

Fotografiu uložte ako:

`assets/brokers/<slug>/photo.jpg`

Build ju prekopíruje do `dist/<slug>/photo.jpg`, použije v Open Graph a vloží do VCF. Placeholder sa nepoužíva; bez fotografie build zlyhá.

### Automatické centrovanie tváre

Fotografický výrez používa CSS:

```css
object-fit: cover;
object-position: <photoPosition>;
```

Automatická detekcia beží lokálne cez Node helper `scripts/photo-crop.mjs` a knižnicu `sharp`; fotografie sa neodosielajú do cloudu. Bežný build detekciu nespúšťa, používa už uloženú hodnotu z JSON.

Režimy:

- `photoPositionMode: "auto"` - hodnota vznikla automatickým výpočtom.
- `photoPositionMode: "manual"` - ručne nastavený výrez, automatika ho neprepíše.
- `photoPositionMode: "needs_review"` - tvár sa nenašla alebo je fotografia nejednoznačná, treba ručnú kontrolu.

CLI detekcia jednej fotografie:

```powershell
node scripts/photo-crop.mjs detect --photo "C:\cesta\photo.jpg"
```

Read-only kalibrácia všetkých vstupných priečinkov:

```powershell
node scripts/photo-crop.mjs calibrate --folder "C:\cesta\Makléri" --review outputs/photo-review
```

Výstup obsahuje `CURRENT` a `SUGGESTED` pre každého makléra a lokálny vizuálny report `outputs/photo-review/index.html`. Tento krok nemení `broker.json`; hodnoty sa zapisujú až po manuálnom schválení v samostatnej dátovej etape.

Interaktívny review editor sa spúšťa lokálne cez server viazaný iba na `127.0.0.1`:

```powershell
node scripts/photo-review-server.mjs --folder "C:\cesta\Makléri" --port 4174
```

Editor ukladá iba pracovné rozhodnutia do `outputs/photo-review/review-state.json`. Po schválení všetkých kariet vytvorí `outputs/photo-review/approved-calibration.json`; stále nemení `data/brokers/`, `data/status/` ani `assets/brokers/`. Súbor obsahuje `KEEP`, `APPLY_SUGGESTED` alebo `MANUAL_ADJUST` a výslednú `photoPosition`, ktorú možno aplikovať až v samostatnej dátovej etape.

Tlačidlo `Skontrolovať zarovnanie fotografií` vo Windows GUI najprv vytvorí kalibračný scan, potom spustí tento lokálny editor a otvorí URL typu `http://127.0.0.1:4174/photo-review/`. Pri opakovanom spustení ukončí iba vlastný predchádzajúci review server proces.

## VCF

VCF sa generuje automaticky vo formáte vCard 3.0 s CRLF koncami riadkov a Base64 JPEG fotografiou.

VCF obsahuje:

- pracovný web,
- WhatsApp URL,
- Facebook URL,
- Instagram URL,
- `X-SOCIALPROFILE` polia,
- Apple kompatibilné `itemN.URL` a `itemN.X-ABLabel` polia.

Android, iPhone, Google Kontakty a Outlook môžu vlastné sociálne polia zobrazovať rozdielne. Preto zostávajú všetky sociálne odkazy aj ako tlačidlá na webovej vizitke.

## QR

QR sa generuje automaticky do:

`dist/<slug>/qr.png`

Obsahuje finálnu produkčnú URL podľa `SITE_URL` a `BASE_PATH`.

## Logo a pozadie

Spoločný branding je v:

- `assets/branding/logo.png`
- `assets/branding/background.png`

Build skončí FAIL, ak niektorý súbor chýba alebo nie je PNG. Logo sa zobrazuje v hornej časti vizitky a odkazuje na `https://www.wfmreality.sk/`. Pozadie sa kopíruje do `dist/assets/branding/background.png` a používa sa cez CSS s tmavou vrstvou kvôli čitateľnosti.

Firemné farby a cesty k brandingu sa menia v `config/company.json`.

## Deaktivovanie makléra

V JSON nastavte:

```json
"active": false
```

Maklér sa nezobrazí na koreňovej stránke a nebude mať generovaný výstup.

## NFC Tools

Zapíšte iba finálnu produkčnú URL vizitky:

1. Write
2. Add a record
3. URL / URI
4. vložiť finálnu URL
5. Write

Čip nezamykajte pred testom na Androide a iPhone.

## Rollback

Netlify: vrátiť predchádzajúci deploy v Netlify UI.

GitHub Pages: revertovať commit na `main` a nechať workflow znova nasadiť predchádzajúci stav.

Lokálny návrat na stav pred aplikáciou:

```powershell
git reset --hard backup-before-import-app-20260802
```

Použite iba vtedy, keď chcete zahodiť všetky neskoršie lokálne zmeny.

## Bežné chyby

- `Fotografia neexistuje` - vložte `assets/brokers/<slug>/photo.jpg`.
- `Telefón nie je E.164` - telefón musí byť napríklad `+421904882685`.
- `Duplicitný slug` - každý maklér musí mať unikátny slug.
- `QR sa nedá dekódovať` - zopakujte build a test.
- `Branding súbor chýba` - doplňte `assets/branding/logo.png` alebo `assets/branding/background.png`.
- `Priečinok musí obsahovať presne jeden VCF súbor` - odstráňte alebo presuňte duplicitný VCF zo vstupného priečinka.
- `Priečinok musí obsahovať presne jednu fotografiu` - nechajte vo vstupnom priečinku iba jednu fotku.
- GitHub token neplatný - spustite `gh auth login --hostname github.com --web --git-protocol https`.


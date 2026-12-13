# LUCKORA — Flutter app

**Dream • Play • Win.** Bangla prize-draw app for
[lottery.droplomart.com.bd](https://lottery.droplomart.com.bd), dark-green +
gold theme matching the logo (`assets/logo.png`, launcher icon
`assets/icon.png` — logo on dark green `#062B1B`).

Single-file app: everything lives in `lib/main.dart`. No secrets, no
in-app payment — the buy button opens the campaign page in the external
browser.

## Screens

Bottom navigation: **হোম (Home) · বিজয়ী (Winners) · যাচাই (Verify) ·
আমার টিকেট (My Tickets) · প্রোফাইল (Profile)**

- **Splash** — logo, restores saved session, warms `config`.
- **Home** — announcement from `config`, campaign cards (image, prize,
  ticket price, sold/total progress, live countdown to draw), pull-to-refresh.
- **Campaign detail** — full info + countdown; **টিকেট কিনুন** opens
  `https://lottery.droplomart.com.bd/campaign.php?id=<id>` in the browser.
- **Winners / Results** — tabbed; red/gold winner cards (photo, ticket
  badge, prize) and completed-draw results list.
- **Verify** — ticket number form → validity / winner result card.
- **Login** — `identifier` + `password`; token + user cached in
  `shared_preferences`; register / forgot-password open the website.
- **My Tickets** — my tickets + my orders tabs (login required).
- **Profile** — `me` details, support form, policy links, logout
  (server call + local session clear).

Every list screen has pull-to-refresh and error + retry states.

## API

Base: `https://lottery.droplomart.com.bd/api/`
Every response is JSON `{ "ok": true|false, "data": ..., "error": ... }`.
Authenticated calls send `Authorization: Bearer <token>`.

| Endpoint | Method | Used for |
|---|---|---|
| `config` | GET | announcement / app config |
| `campaigns` | GET | home campaign list |
| `campaign?id=<id>` | GET | campaign detail |
| `winners` | GET | winner showcase |
| `results` | GET | completed draws |
| `verify?ticket=<no>` | GET | ticket verification |
| `login` | POST `{identifier, password}` → `{token, user}` | login |
| `me` | GET | profile |
| `my_tickets` | GET | my tickets |
| `my_orders` | GET | my orders |
| `support` | POST `{name, phone, email, subject, message}` | support form |
| `logout` | POST | logout |

Field names are read defensively with aliases (e.g. `title`/`name`,
`ticket_no`/`ticket`, `draw_date`/`end_date`, `image_url`/`image`), and
list payloads may be a bare list or wrapped (`{campaigns: [...]}` etc.),
so minor API shape changes won't break the UI. Relative image paths are
resolved against the site root.

## Build

Pinned toolchain (same as DROPLO EARN): **Flutter 3.35.7, Java 17**,
Dart SDK `>=3.9.0 <4.0.0`. Dependencies: `http ^1.2.2`,
`shared_preferences ^2.3.3`, `url_launcher ^6.3.1`
(dev: `flutter_launcher_icons ^0.14.3`).

The repo intentionally contains only `lib/`, `assets/`, `pubspec.yaml`
and the workflow — no `android/` folder. CI creates it:

1. `flutter create --platforms=android --org com.droplomart --project-name luckora .`
   (preserving `lib/`, `pubspec.yaml`, `assets/`)
2. Patches `AndroidManifest.xml`: `INTERNET` permission, label `LUCKORA`
   → package `com.droplomart.luckora`
3. `flutter pub get` → `flutter analyze` → launcher icons
4. `flutter build apk --release --split-per-abi`
5. **Emulator smoke test**: x86_64 debug APK installed and launched on an
   API 34 emulator; the build fails on any `FATAL EXCEPTION` or if the
   process dies.
6. APKs uploaded as artifact `luckora-build-<run_number>` (14-day retention).

Local build (if you have Flutter 3.35.7):

```bash
flutter create --platforms=android --org com.droplomart --project-name luckora .
# restore lib/, pubspec.yaml, assets/ if create overwrote them, then:
flutter pub get
dart run flutter_launcher_icons
flutter run
```

## Notes

- Release APKs use Flutter's default debug signing until a release
  keystore is configured — fine for direct APK sharing/testing, required
  to change before any Play Store submission.
- Ticket purchase/payment deliberately happens on the website, not in-app.
- Logo source: `../logo-original.png`; `assets/logo.png` is the
  white-background-removed, trimmed version; `assets/icon.png` is the
  logo centred on dark green at 1024×1024.

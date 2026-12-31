<div align="center">

<h1>
<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-dark.png">
<img src="docs/images/logo-light.png" width="360" alt="Torna">
</picture>
</h1>

**Transform Or Reshape Nearly Anything**

macOS için, sandbox içinde çalışan ve asla internete bağlanmayan dosya dönüştürücü.
Dosyayı sürükleyin, bir tuşu basılı tutun, çarka bırakın.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black)
![Swift 6](https://img.shields.io/badge/Swift-6-orange)
[![Lisans: MIT](https://img.shields.io/badge/lisans-MIT-blue)](LICENSE)

[English](README.md) · **Türkçe**

</div>

| Shift: dönüştür | Command: araçlar | Control: dosya eylemleri |
|:---:|:---:|:---:|
| <img src="docs/images/wheel-convert-tr.png" width="240" alt="Çıktı formatlarını gösteren çark"> | <img src="docs/images/wheel-tools-tr.png" width="240" alt="Araçları gösteren çark"> | <img src="docs/images/wheel-actions-tr.png" width="240" alt="Dosya eylemlerini gösteren çark"> |

## Önce güvenlik

Başkalarından gelen dosyalar zararlı olabilir ve bir dönüştürücü bunlardan çok sayıda açar. Torna bunun üzerine kuruldu:

| | |
|---|---|
| 🔒 **Her şey sandbox içinde çalışır** | macOS, uygulamayı ve dönüştürücüsünü diğer dosyalarınızdan ayrı tutar. Torna yalnızca sizin verdiğiniz dosya ve klasörlere ulaşır. |
| 🧱 **Dosyalar ayrı bir süreçte açılır** | Dönüştürücünün yetkisi uygulamadan da azdır: ağ yok, dosya yolu yok, klasörlerinize erişim yok. Zararlı bir dosya onu ele geçirse bile orada kapalı kalır. |
| 📡 **Ağ yok, bunu macOS uygular** | Torna'nın ağ izni yoktur, bu yüzden dosyalarınızı hiçbir yere gönderemez. Hesap, kullanım verisi toplama ve güncelleme denetimi de yoktur. |
| 🔍 **Hiçbir dosyaya güvenilmez** | Tür, ada değil içeriğe bakılarak denetlenir. Sınırlar, zip bombalarını ve dev görselleri durdurur. Belgelerdeki bağlantı ve betikler asla yüklenmez. |
| 📄 **Orijinaller olduğu gibi kalır** | Sonuçlar yeni dosyadır, hiçbir şeyin üzerine yazılmaz. Orijinali yalnızca **Taşı** eylemi taşır. |
| 🕶️ **Günlükte verileriniz yoktur** | Dosya adı, yol, içerik ve parola hiçbir zaman günlüğe yazılmaz. Günlük Mac'inizden çıkmaz. |

Sözümüze güvenmek zorunda değilsiniz. Şu komutlar kurulu uygulamanın bütün izinlerini gösterir, aralarında ağ izni yoktur:

```sh
codesign -d --entitlements - /Applications/Torna.app
codesign -d --entitlements - /Applications/Torna.app/Contents/XPCServices/ConversionService.xpc
```

[Tehdit modeli](docs/tr/threat-model.md) 27 tehdidi, her birine karşı ne yapıldığını ve kalan riskleri listeler. Hiçbir yazılım kusursuz değildir ve bağımsız bir denetim yapılmadı. Bir sorun bulursanız lütfen [gizli olarak bildirin](docs/tr/SECURITY.md).

## Ayrıca

- **Neyin kaybolduğunu söyler.** Dipnot, formül veya ikinci ses izi aktarılamazsa sonuç satırı bunu yazar.
- **Raf dosyaları toplar.** Farklı klasörlerdeki dosyaları rafa koyun, birlikte dönüştürün ve sonuçları istediğiniz yere sürükleyin.
- **Türkçe ve İngilizce.** Klavye ve VoiceOver ile de kullanılır.

## Formatlar

| Tür | Okunan | Yazılan |
|---|---|---|
| Görsel | JPG, PNG, HEIC, TIFF, BMP, WEBP, AVIF, GIF, SVG | JPG, PNG, HEIC, TIFF, BMP, WEBP, AVIF, PDF |
| Belge | PDF, DOCX, TXT, MD, RTF, RTFD, HTML, EPUB, PAGES, PPTX, PPT | PDF, DOCX, TXT, MD, RTF, HTML, EPUB; PDF'ten ayrıca XLSX ve PPTX |
| Tablo | XLSX, XLS, ODS, CSV, TSV | XLSX, ODS, CSV, TSV, PDF |
| Altyazı | SRT, VTT | SRT, VTT |
| Ses | WAV, M4A, AIFF, MP3, FLAC, OGG, OPUS | aynıları (OGG içinde Opus) |
| Video | MOV, MP4, MKV, WEBM, AVI | MOV, MP4, MKV, GIF, M4A, MP3 |
| Arşiv | ZIP, TAR, GZ | ZIP, TAR, GZ |

Çark yalnızca seçtiğiniz dosyalar için mümkün olanları gösterir. Sınırlar [kullanım kılavuzunda](docs/user/tr.md) anlatılır.

## Araçlar

| Neyin için | Araçlar |
|---|---|
| Görsel | Düzenle, Kırp, İşaretle, Çerçeve, Kolaj, Gizle, PDF Yap, QR Oku |
| PDF | Birleştir, Böl, Sayfalar |
| Video | Kısalt, Kırp, Hız, Birleştir, Böl, Kare Yakala, Sesi Kaldır, Gizle |
| Ses | Kısalt, Sesi Eşitle, Kanallar, Gizle, Sesten Video |
| Birden çok tür | Sıkıştır, Bilgiler, Arşivi Aç |

## Kurulum

1. [Son sürümden](https://github.com/ethemdemirhan/torna-app/releases/latest) `Torna-0.1.5.dmg` dosyasını indirin. macOS 14 veya sonrasında, Apple Silicon ve Intel Mac'lerde çalışır.
2. Dosyayı açıp Torna'yı **Applications** klasörüne sürükleyin. Başka bir klasör de olur, örneğin ev klasörünüzdeki bir klasör.
3. Torna'yı açın. macOS uygulamayı doğrulayamadığını söyler, nedeni aşağıda.
4. **Sistem Ayarları → Gizlilik ve Güvenlik** bölümünü açın, aşağı inin ve Torna'nın yanındaki **Yine de Aç** düğmesine basın. Bu, her sürüm için bir kez gerekir. macOS yönetici parolası isteyebilir, kurumlar da yönettikleri Mac'lerde bu adımı kapatabilir.

**Neden uyarı çıkıyor?** Apple yalnızca ücretli üyeliği olan geliştiricilerin uygulamalarını denetler, bu projenin henüz üyeliği yok. Bu yüzden uygulama Apple onaylı (notarized) değil. İndirilen dosyaya güvenmek istemezseniz uygulamayı kaynağından derleyebilirsiniz. İndirdiğiniz dosyayı yayımlanan özetle karşılaştırmak için:

```sh
shasum -a 256 ~/Downloads/Torna-0.1.5.dmg
```

### Kaynaktan derlemek

macOS 14 veya sonrası ve Xcode 26 veya sonrası gerekir.

```sh
git clone https://github.com/ethemdemirhan/torna-app.git
cd torna-app
scripts/build.sh Release
open .build/Release/Torna.app
```

0.1.0 sürümü Apple Silicon üzerinde macOS 26 ve 27 ile, 0.1.1 ile 0.1.5 arasındaki sürümler macOS 27 ile denendi. macOS 14, macOS 15 ve Intel Mac'ler henüz denenmedi, geri bildiriminizi bekleriz.

### Güncelleme

Torna güncellemeleri kendisi denetlemez. Yeni sürümler [sürümler sayfasında](https://github.com/ethemdemirhan/torna-app/releases) yayımlanır, GitHub'da **Watch → Custom → Releases** seçerseniz size bildirilir.

Dosyalarınız ve ayarlarınız kalır. Torna'nın kapanması gerektiği için raf listesi boşalır.

- **İndirilen uygulama:** Torna'dan çıkın, yeni `.dmg` dosyasını yukarıdaki gibi kurun ve **Değiştir** seçeneğini seçin.
- **Kaynaktan derlenen uygulama:** `torna-app` klasöründe şunu çalıştırın. Torna'dan çıkar, yeni sürümü çeker, derler ve açar:

```sh
osascript -e 'quit app "Torna"' &&
  git pull --ff-only &&
  scripts/build.sh Release &&
  open .build/Release/Torna.app
```

Uygulamayı **Applications** klasörüne kopyaladıysanız oradakini `.build/Release` içindeki yenisiyle değiştirin. macOS bir kez Terminal'in Torna'yı denetlemesine izin verip vermediğinizi, güncellemeden sonra da klasör izinlerini yeniden sorabilir.

## Belgeler

| Belge | İçerik |
|---|---|
| [Kullanım kılavuzu](docs/user/tr.md) | Dönüştürme, araçlar, ayarlar, sorun giderme |
| [Mimari](docs/tr/architecture.md) | Süreçler, modüller, bir dosyanın yolu |
| [Tehdit modeli](docs/tr/threat-model.md) | Neler ters gidebilir, ne yapıldı, kalan riskler |
| [Loglama](docs/tr/logging.md) | Olaylar ve hata kodları |
| [Yayın](docs/tr/release.md) | Paketleme, imza, Apple onayı |
| [Değişiklikler](CHANGELOG.md) | Sürümlerde ne değişti (İngilizce) |

## Katkı

Hata bildirimleri ve pull request'ler memnuniyetle karşılanır. Önce [katkı rehberini](docs/tr/CONTRIBUTING.md) okuyun. Güvenlik sorunlarını [güvenlik politikasında](docs/tr/SECURITY.md) anlatıldığı gibi gizli bildirin.

## Lisans

[MIT](LICENSE). MP3 kodlayıcısı (LAME, LGPL) ve WEBP kodlayıcısı (libwebp, BSD) kendi lisanslarını korur: [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

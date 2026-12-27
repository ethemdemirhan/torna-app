# Mimari

[English](../architecture.md) · **Türkçe**

## Süreçler

```
Finder ──sürükleme──▶ UYGULAMA (sandbox)                 XPC SERVİSİ (sandbox, daha az yetki)
                      App ─▶ Core ─▶ FileSecurity         FileSecurity (denetim, sınırlar)
                              │   (aç, yerine koy) ─ FD ─▶ Converters (oku, dönüştür)
                              │ ◀─ ilerleme, olay, sonuç FD   kendi geçici klasörü
                              ▼                                │
                         Observability ◀── log olayları (XPC) ─┘
```

Uygulama pencereleri gösterir ve bayt taşır. Dosyaların içeriğini servis okur. Bozuk veya zararlı bir dosya servisi ele geçirirse orada ağ, yol ve başka dosyalara erişim bulamaz.

## Modüller

| Modül | Görev | Nerede çalışır |
|---|---|---|
| `App` | Pencereler, çark, menüler, ayarlar | Uygulama |
| `Core` | İşlerin sırası, adlar, iptal, raf, geçmiş. Pencereleri bilmez | Uygulama |
| `Wheel` | Çarkın geometrisi ve ne zaman açılacağı | Uygulama |
| `Clipboard` | Panoyu okur, yalnızca kullanıcı yapıştırınca | Uygulama |
| `Localization` | Diller ve metin anahtarları | Uygulama |
| `ServiceBridge` | XPC sözleşmesi, istemci ve servis ucu | İkisi de |
| `FileSecurity` | Tür denetimi, sınırlar, güvenli açma, üzerine yazmadan yerleştirme | İkisi de |
| `ToolPlan` | Araçların ayarları ve kataloğu, ortak çizim kodu | İkisi de |
| `Observability` | Olaylar, hata kodları, trace, log yazmanın tek yolu | İkisi de |
| `Converters` | Okuyucular, yazıcılar ve araçlar | Servis |

`Engines/` tek üçüncü taraf kodu, libwebp ve LAME kodlayıcılarını tutar. Onlara dosya değil, önceden çözülmüş piksel ve ses örnekleri gider. `scripts/lint.sh`, bunların `Converters` dışında kullanılmasını ve kaynaklarının değişmesini reddeder.

## Bir dosyanın yolu

1. Uygulama kaynağı `O_NOFOLLOW` ile bir kez açar, `fstat` ile normal dosya olduğunu denetler. Bundan sonra yol yerine bu dosya tanıtıcısı (FD) kullanılır, böylece dosya denetimle kullanım arasında değiştirilemez.
2. Salt okunur FD servise gider. Servis yolu ve adı hiç öğrenmez.
3. Servis içeriği boyut sınırı içinde kendi `0700` klasörüne kopyalar.
4. Türü içerikten denetler, sınırları uygular, dönüştürür ve sonucu yeniden açıp denetler.
5. Sonuç, silinmiş bir dosyanın salt okunur FD'si olarak döner, geride bir şey kalmaz. Uygulama baytları kopyalar, yorumlamaz.
6. Uygulama hedef klasörde rastgele adlı geçici dosyaya yazar, karantina bilgisinin varlığını denetler ve dosyayı `renamex_np(RENAME_EXCL)` ile yerine koyar. Ad doluysa sıradakini dener ("photo 2.jpg").
7. `RENAME_EXCL` olmayan dosya sistemlerinde dosya `O_CREAT|O_EXCL` ile açılır. Bu da üzerine yazmaz ama atomik değildir, yarım kalan dosya silinir.

## Çark ve klasör izni

- Global izleyiciler yalnızca fare olaylarını görür. Tuşları izlemek Erişilebilirlik izni isterdi, bu yüzden tuşların durumu fare hareket ettiğinde ve sürükleme sırasında kısa aralıklı bir zamanlayıcıyla okunur.
- Sürükleme sırasında yalnızca sürükleme panosunun sayacı ve dosya taşıyıp taşımadığı okunur. Dosya adları bir tuş çarkı açınca okunur, böylece çark dolu açılır, ve sürükleme bitince unutulur.
- İki tuşa birden basmak çark açmaz, böylece Finder'ın kısayolları çalışmayı sürdürür.
- **Dosya Seç** aynı çarkı klavye ve VoiceOver için açar.
- Sandbox, bırakılan dosyanın yanına yazmaya izin vermez. Uygulama klasörü bir kez sorar ve izni security-scoped bookmark olarak hatırlar.

## Dönüştürücüler

- Her tür tek bir ortak modele okunur: `Document`, `Workbook`, `SoundPipe` veya `ArchiveManifest`. Yeni format için tek okuyucu veya tek yazıcı yeter.
- Hangi girdiden hangi çıktının üretilebildiğini `FormatCatalog` söyler. Çark bunu okur, servis her isteği aynı katalogla yeniden denetler.
- HTML, RTF, SVG, Office, EPUB, Matroska, TAR ve eski ikili Office dosyalarını bu projenin kodu okur. Tarayıcı motoru kullanılmaz, dosyanın gösterdiği hiçbir şey yüklenmez.
- MOV ve MP4 mümkünse yeniden sıkıştırılmadan paketlenir. Mümkün değilse sonuç, sıkıştırıldığını söyler.
- Birden çok sayfa tek FD içinde, boyut listesiyle döner. Uygulama listeyi denetler ve klasörü ancak tamamlanınca gösterir.
- AVFoundation bir iş parçacığını uzun süre tutabilir. Böyle işler kendi iş parçacığında çalışır (`OwnThread`), çözülemeyen videoyu `StallGuard` bitirir. macOS 27.3'ten beri iptal, sistemin beklemesini sona erdirmiyor. Bu yüzden iş onu beklemeden biter, bekleyen iş parçacığı servis süreciyle birlikte kapanır.

## Araçlar

- Bir aracın bütün ayarları tek bir değerdir: `ToolPlan`. Uygulama üretir, servis yeniden denetler. Konumlar görselin kesirleridir, bu yüzden önizleme ile dosya aynı planı kullanır.
- Önizlemeyi de sonucu da `PlanRenderer` çizer, ikisi ayrışamaz.
- **Gizle** pikselleri veya ses örneklerini değiştirir ve her şeyi baştan kodlar. Metadata, küçük önizleme ve ek izler taşınmaz.
- **Arşivi Aç** adları ve içerikleri servisten alır, adları yeniden denetler ve `openat` ile, bağ izlemeden, tamamlanınca görünen gizli bir klasöre yazar.
- Uygulama videoyu ancak servis inceledikten sonra AVPlayer ile oynatır. Uygulamanın kendisinin dosya çözdüğü tek yer burasıdır.

## Dosya eylemleri, raf ve geçmiş

- Orijinali değiştirebilen tek kod `FileMove`dur. Aynı birimde `RENAME_EXCL` ile taşır. Başka birime kopyalar, bayt bayt karşılaştırır, kaynağın değişmediğini denetler ve ancak sonra siler.
- Raf bellekteki bir listedir, dışarı sürüklemede yalnızca kopyalamaya izin verir. Bu sürüklemede çark açılmaz.
- Geçmiş, son 50 dönüşüm ve taşımayı uygulamanın özel klasöründeki tek dosyada tutar.

## İptal, süre sınırları ve çökme

- Bir işlemin dosyaları sırayla işlenir. Servis ayrı işlemlere aynı anda yanıt verir.
- Süre sınırı toplam süreyi değil, ilerleme olmadan geçen süreyi sayar.
- İptal edilen iş iki saniyede durmazsa servis süreci sonlandırılır.
- Bağlantı koparsa iş `SERVICE_CRASHED` ile biter, sıradaki iş yeni bir süreç alır.
- Servis 15 saniye boşta kalınca kapanır. Her işten sonra kapatmak, macOS'in sonraki başlatmayı yaklaşık 10 saniye geciktirmesine yol açtı.
- Geride kalan geçici dosyalar, uygulamanın başka bir kopyası çalışmıyorsa sonraki açılışta silinir.

## Log ve trace

Her kullanıcı işleminin `traceId`, her dosyanın `jobId`, her adımın `spanId` değeri vardır. Bunlar XPC sınırını da geçer. Log dosyasına yalnızca uygulama yazar. Servisten gelen olaylara güvenilmez: boyut, sıklık, alanlar ve kimlikler denetlenir.

```
operation ─┬─ job-01 conversion ─┬─ input.open         Uygulama
           │                     ├─ xpc.request  ─┬─ input.snapshot   Servis
           │                     │                ├─ input.validate   Servis
           │                     │                ├─ convert          Servis
           │                     │                └─ output.verify    Servis
           │                     └─ output.commit      Uygulama
           └─ job-02 conversion ─┬─ input.open
                                 └─ xpc.request  ─┬─ input.snapshot
                                                  └─ input.validate   ✗ rejected
```

Her iş tek bir sonuç olayıyla biter. Bütün olaylar ve hata kodları: [Loglama](logging.md).

# Kullanım kılavuzu

## Kurulum

1. Kurulum dosyasını (`.dmg`) açın, uygulamayı **Applications** klasörüne sürükleyin. Başka bir klasör de olur, örneğin ev klasörünüzdeki bir klasör.
2. Uygulamayı açın. macOS ilk seferde uygulamayı doğrulayamadığını söyler: **Sistem Ayarları → Gizlilik ve Güvenlik → Yine de Aç** ile izin verin. Menü çubuğunda bir simge belirir. Pencereyi kapatsanız veya Dock'ta **Çık** deseniz de uygulama orada çalışmayı sürdürür. Tamamen kapatmak için o simgenin menüsündeki çıkış komutunu seçin.
3. Dil için: **Settings → General → Language → Türkçe**.

Kaldırmak için uygulamadan çıkın ve onu Çöp Sepeti'ne taşıyın. Ayarlar, geçmiş ve günlük `~/Library/Containers` içinde, uygulamanın kendi klasöründe kalır.

## Dönüştürme

1. Finder'da dosyaları veya bir klasörü sürüklemeye başlayın.
2. Sürüklerken **Shift** tuşunu basılı tutun. İmlecin çevresinde çark açılır.
3. Bir formatın üstüne bırakın. Vazgeçmek için ortadaki **İptal**'e bırakın.

Sonuç orijinalin yanına kaydedilir. İlk seferde uygulama o klasör için izin ister. Aynı adda dosya varsa yeni dosyanın adına numara eklenir.

| Tuş | Çark |
|---|---|
| Shift | Dönüştür |
| Control | Dosya eylemi: AirDrop, Raf, Kopyala, Yolu Kopyala, Terminal, Taşı |
| Command | Araç: Kırp, Sıkıştır, Birleştir, Böl, Gizle, Kısalt ve diğerleri |

Sürüklemeden de kullanabilirsiniz: **Dosya → Dosya Seç…**, ya da ana pencerede Command+V ile dosya, görsel veya metin yapıştırın. Çark ok tuşları ve VoiceOver ile de çalışır.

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

Çark yalnızca seçtiğiniz dosyalar için mümkün olanları gösterir. Aktarılamayan bir şey varsa (ör. dipnot, formül, ikinci ses izi) sonuç satırı bunu söyler.

## Bilmeniz iyi olur

- **PDF'ten Office'e:** Metin ve temel yapı aktarılır, sayfa düzeni değil. Tablosu bulunamayan veya taranmış sayfalar resim olabilir.
- **PAGES:** Yalnızca dosyanın içindeki önizleme kullanılır, bazen yalnızca ilk sayfadır.
- **Gizle (Redact):** Gizli bilgi için **Düz siyah** kullanın. Bulanık veya pikselli alanlar bazen geri çözülebilir. Dosya adı değişmez.
- **Konum:** Fotoğraf konum bilgisi taşıyorsa uygulama söyler. Silmek için **Bilgiler** aracını kullanın.
- **Raf:** Dosyaları yalnızca geçici olarak el altında tutar, dosyalar yerinde kalır. Çıkınca boşalır. Farklı klasörlerden dosya toplayıp hepsini birlikte sürükleyin. Raftan sürüklenen dosyalarda Shift, Command ve Control çark açmaz. Dönüştürmek veya düzenlemek için sağ tıklayıp **Dönüştür…** veya **Araçlar…** seçin. Sonuçlar orijinallerin yanına kaydedilir ve rafta da görünür, oradan istediğiniz klasöre sürükleyebilirsiniz.
- **AirDrop:** Aktarımı macOS yapar. Uygulamanın kendisi ağa bağlanamaz.

## Ayarlar

- **Genel:** dil, görünüm, oturum açılınca başlatma, geçmiş, günlük süresi ve boyutu
- **Sonuçlar:** sonuçların klasörü, yapıştırılanların klasörü, format başına kalite
- **Çark:** tuşlar, çark boyutu, çarkta görünen dilimler

## Sorun giderme

| Sorun | Çözüm |
|---|---|
| Çark açılmıyor | Önce sürüklemeye başlayın, tuşa sonra basın. Tek tuş basılı olmalı. Uygulama menü çubuğunda çalışıyor olmalı. Ayarlar → Çark'ta tuş **Kapalı** olmasın |
| Command ile bırakınca dosya taşındı | Finder Command'ı taşımak için kullanır. Dosyayı çarkın üstüne bırakın, dışına değil |
| "Dosya bozuk" veya "tür uyuşmuyor" | Dosyanın içeriği uzantısına uymuyor ya da eksik. Dosyayı kaynağından yeniden alın |
| Klasör izni yeniden soruluyor | Klasör taşınmış veya disk değişmiş olabilir. İzni bir kez daha verin |
| Parolalı PDF | Parola sorulur ve saklanmaz. Yeni dosya parolasız açılır |
| MKV veya WEBM dönüşmüyor | Görüntünün kodeği bu Mac'te desteklenmiyor olabilir (ör. VP8, donanımsız AV1) |
| İlk taranmış PDF bir dakikadan uzun sürüyor | macOS metin tanımayı uygulama için bir kez hazırlar, güncellemeden sonra yineleyebilir. Sonraki taramalar saniyeler sürer |
| Dönüşüm uzun süre bekledi | Çok ağır veya bozuk dosyada servis durdurulur ve hata gösterilir. Sonraki dosya etkilenmez, ama birkaç saniye gecikebilir |
| Oturum açılınca başlamıyor | Sistem Ayarları → Genel → Oturum Açma Öğeleri bölümünde uygulamaya izin verin |
| macOS uygulamayı açmıyor | Uygulama Apple onaylı (notarized) değildir. Projenin GitHub sayfasından indirdiyseniz **Sistem Ayarları → Gizlilik ve Güvenlik → Yine de Aç** yolunu kullanın |

Yardım isterken: hata penceresindeki **Hata kodu** ve **İz kimliği**ni iletin. **Pencere → Günlüğü Göster → Tanılama Dosyası Oluştur…** ile kaydedilen dosyada dosya adı, yol veya içerik bulunmaz; kaydetmeden önce tamamını görürsünüz.

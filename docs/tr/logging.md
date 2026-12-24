# Loglama

[English](../logging.md) · **Türkçe**

Loglar `~/Library/Containers/<bundle id>/Data/Library/Logs/Events/` altında `events-YYYY-MM-DD-NNN.jsonl` dosyalarında durur. Klasör `0700`, dosya `0600`. Dosya 5 MB'ta veya gün (UTC) değişince döner, 14 gün saklanır. Bir işlemi görmek için: `scripts/trace.sh <traceId>`.

Bütün metin değerleri kapalı enum'lardan gelir (`Vocabulary.swift`). Dosya adı, yol veya içerik yazacak bir alan yoktur. Yeni alan eklemek gizlilik kararıdır.

## Olaylar

| Olay | Seviye | Anlamı | Ne yapmalı |
|---|---|---|---|
| `app.started` | INFO | Uygulama açıldı | |
| `settings.language_changed` | INFO | Arayüz dili değişti | |
| `settings.history_changed` | INFO | Geçmiş açıldı veya kapatıldı | |
| `settings.log_changed` | INFO | Log dosyası boyutu veya saklama süresi değişti | |
| `settings.login_item_changed` | INFO | Oturum açılınca başlatma açıldı veya kapatıldı | |
| `settings.login_item_failed` | WARN | macOS oturum açma öğesini değiştirmedi | Sistem Ayarları → Genel → Oturum Açma Öğeleri'ne bak |
| `wheel.opened` | INFO | Çark açıldı, iz burada başlar. `wheel` hangi çark olduğunu verir | |
| `wheel.dismissed` | INFO | Çark seçim yapılmadan kapandı | |
| `paste.rejected` | INFO | Pano içeriği alınmadı, `errorCode` nedeni verir. Kod yoksa kullanıcı klasör seçmekten vazgeçti | |
| `operation.started` | INFO | Kullanıcı işlemi başladı, `jobCount` dosya sayısıdır | |
| `operation.finished` | INFO | İşlem bitti, sayılar sonuçları verir | `failedCount` sıfır değilse işlerin sonuç olayına bak |
| `conversion.started` | INFO | Bir dosyanın dönüşümü başladı | |
| `conversion.completed` | INFO | Dönüşüm bitti, sonuç kaydedildi | |
| `conversion.failed` | ERROR | Dönüşüm başarısız, `errorCode` nedeni verir | Hata kodu tablosuna bak |
| `conversion.cancelled` | INFO | Kullanıcı iptal etti | |
| `action.started` | INFO | Bir dosya için eylem başladı, `action` eylemi verir | |
| `action.completed` | INFO | Eylem bitti. AirDrop için yalnızca dosyaların macOS'e devredildiğini gösterir, çünkü macOS pencere iptal edilince de aynı yanıtı verir | |
| `action.failed` | ERROR | Eylem başarısız, `errorCode` nedeni verir | Hata kodu tablosuna bak |
| `action.cancelled` | INFO | Kullanıcı vazgeçti | |
| `preview.started` | INFO | Önizleme istendi | |
| `preview.completed` | INFO | Önizleme çizildi | |
| `preview.failed` | ERROR | Önizleme çizilemedi, `errorCode` nedeni verir | Hata kodu tablosuna bak |
| `preview.cancelled` | INFO | Önizleme bitmeden kapatıldı | |
| `tool.started` | INFO | Araç işi başladı. `tool` hangi araç olduğunu verir | |
| `tool.completed` | INFO | Araç işi bitti | |
| `tool.failed` | ERROR | Araç işi başarısız, `errorCode` nedeni verir | Hata kodu tablosuna bak |
| `tool.cancelled` | INFO | Araç işi iptal edildi | |
| `library.read_failed` | WARN | Geçmiş dosyası okunamadı, geçmiş boş başladı | Dosya bozuk veya eski sürümden olabilir |
| `library.write_failed` | WARN | Geçmiş kaydedilemedi | Disk alanına ve sandbox klasörünün iznine bak |
| `step.finished` | INFO | Bir adım bitti, `step` ve `outcome` taşır | İlk `rejected` veya `failed` adım sorunun yeridir |
| `storage.stale_files_removed` | INFO | Önceki çalışmadan kalan geçici dosyalar silindi | Sık görülüyorsa çökme ara |
| `storage.stale_files_failed` | WARN | Kalan geçici dosyalar silinemedi | Sandbox klasörünün izinlerine bak |
| `service.event_rejected` | WARN | Servisten gelen log olayı bu işe uymadığı için reddedildi | Sürüm uyuşmazlığı veya ele geçirilmiş servis olabilir, dosyayı incele |
| `log.records_dropped` | WARN | `recordCount` kayıt yazılamadı | Disk alanına ve klasör iznine bak |

Her iş tek sonuç olayıyla biter: `completed`, `failed` veya `cancelled`.

## Adımlar

| Adım | Nerede |
|---|---|
| `input.scan` | Uygulama bırakılan klasörlerde dosya arar |
| `input.open` | Uygulama kaynağı açar |
| `xpc.request` | Uygulama servisten cevap bekler |
| `input.snapshot` | Servis özel kopya alır |
| `input.validate` | Servis içeriği denetler |
| `convert` | Servis dönüştürür |
| `output.verify` | Servis çıktıyı yeniden açıp denetler |
| `output.authorize` | Uygulama hedef klasör iznini alır, gerekirse kullanıcıya sorar |
| `output.commit` | Uygulama çıktıyı yerine koyar |
| `action.perform` | Uygulama eylemi sisteme devreder (pano, AirDrop, Terminal, raf) |
| `file.move` | Uygulama dosyayı taşır |
| `preview.render` | Servis önizlemeyi çizer |
| `tool.apply` | Servis aracı özel kopyaya uygular |

`outcome`: `ok`, `rejected` (girdi bilerek reddedildi), `failed`, `cancelled`.

## Hata kodları

Kodlar kalıcıdır, yeniden kullanılmaz.

| Kod | Anlamı | Çözüm |
|---|---|---|
| `INPUT_OPEN_FAILED` | Kaynak açılamadı | Dosya silinmiş veya izin yok |
| `INPUT_SYMLINK_REJECTED` | Kaynak sembolik bağ | Asıl dosyayı kullan |
| `INPUT_NOT_REGULAR_FILE` | Klasör, pipe veya aygıt | Normal dosya kullan |
| `INPUT_EMPTY` | Dosya boş | Kaynağı denetle |
| `INPUT_TOO_LARGE` | Boyut sınırı aşıldı | `Limits.swift` |
| `INPUT_TYPE_UNSUPPORTED` | Tür desteklenmiyor | Desteklenen formatlara bak |
| `INPUT_TYPE_MISMATCH` | İçerik uzantıyla uyuşmuyor | Dosyanın gerçek türünü denetle |
| `INPUT_TOO_MANY_FILES` | Bir işlemde izin verilenden çok dosya | Daha az dosya seç, `Limits.swift` |
| `INPUT_TOO_MANY_PIXELS` | Görsel piksel sınırını aşıyor | `Limits.swift` |
| `INPUT_DAMAGED` | Dosya bozuk veya yarım | Dosyayı yeniden edin |
| `INPUT_TOO_MANY_PAGES` | Sayfa sınırı aşıldı | `Limits.swift` |
| `INPUT_TOO_LONG` | Süre sınırı aşıldı | `Limits.swift` |
| `INPUT_ARCHIVE_UNSAFE` | DOCX arşivinde veya XML'inde güvenli olmayan yapı: yol kaçışı, bağ, aşırı sıkışma, DOCTYPE | Dosyayı güvenilmez say, kaynağını denetle |
| `INPUT_ENCODING_UNSUPPORTED` | Metin UTF-8 veya UTF-16 değil | Dosyayı UTF-8 olarak kaydet |
| `INPUT_PROTECTED` | Şifreli, DRM'li veya kopyalamaya kapalı | Sahibinden korumasız sürümünü iste |
| `INPUT_EXTERNAL_REFERENCE` | Video kendi verisini taşımıyor, başka dosyaya işaret ediyor | Kaynağı tam video olarak dışa aktar |
| `INPUT_NO_TEXT` | Belgede metin yok, OCR da bulamadı | Dosyanın içeriğini denetle |
| `INPUT_NO_AUDIO` | Videoda ses yok | |
| `INPUT_CODEC_UNSUPPORTED` | Dosyanın içindeki görüntü veya ses, bu Mac'in çözemediği bir kodekle yazılmış (örneğin VP8, Vorbis) | |
| `PDF_PASSWORD_REQUIRED` | PDF parola istiyor | Parolasını kaldırılmış sürümünü kullan |
| `PASTE_CONCEALED` | Pano içeriği gizli veya geçici işaretli | Beklenen davranış, parola yöneticileri böyle işaretler |
| `PASTE_EMPTY` | Panoda dosya, görsel veya metin yok | |
| `CONVERSION_UNSUPPORTED` | Bu format çifti katalogda yok | `FormatCatalog.swift` |
| `CONVERSION_FAILED` | Dönüştürücü çıktı üretemedi | `convert` adımına ve girdi boyutuna bak |
| `OUTPUT_INVALID` | Çıktı yeniden açılamadı veya boyutu farklı | Aynı dosyayla yeniden dene, dönüştürücüyü incele |
| `INPUT_SNAPSHOT_FAILED` | Servis özel kopya alamadı | Servisin geçici klasörüne bak |
| `TEMP_FOLDER_FAILED` | Geçici klasör oluşturulamadı veya silinemedi | Disk ve sandbox izinleri |
| `DISK_FULL` | Boş alan yetmedi | Yer aç |
| `OUTPUT_FOLDER_DENIED` | Hedefe yazma izni yok | Klasör iznini yeniden ver |
| `OUTPUT_NAME_UNAVAILABLE` | 1000 denemede boş ad bulunamadı | Klasörü düzenle |
| `OUTPUT_WRITE_FAILED` | Çıktı yazılamadı | Birimin bağlı olduğunu denetle |
| `OUTPUT_TOO_LARGE` | Çıktı sınırı aşıldı | `Limits.swift` |
| `OUTPUT_QUARANTINE_MISSING` | Karantina bilgisi korunamadı, çıktı silindi | Hedef dosya sistemi genişletilmiş öznitelik desteklemiyor olabilir |
| `MOVE_DESTINATION_INVALID` | Dosya zaten o klasörde veya klasör kendi içine taşınıyor | Başka klasör seç |
| `MOVE_FOLDER_UNSUPPORTED` | Klasör başka bir birime taşınamaz | Finder ile kopyala |
| `MOVE_SOURCE_CHANGED` | Dosya taşınırken değişti, yerinde bırakıldı | Dosyayı kullanan uygulamayı kapatıp yinele |
| `MOVE_SOURCE_DENIED` | Dosya klasöründen kaldırılamadı, yerinde bırakıldı | Klasörün iznine bak |
| `CLIPBOARD_WRITE_FAILED` | Sistem panoya yazmayı kabul etmedi | Yeniden dene |
| `AIRDROP_FAILED` | AirDrop yok veya gönderemedi | Wi-Fi ve Bluetooth'u denetle |
| `TERMINAL_FAILED` | Klasör Terminal'de açılamadı | Klasör iznine bak |
| `PREVIEW_UNAVAILABLE` | Türün önizlemesi yok | Beklenen davranış |
| `COMPRESSION_NO_GAIN` | Sıkıştırılmış dosya kaynaktan küçük olmadı | Dosya zaten küçük, daha düşük kalite dene |
| `COMPRESSION_TARGET_UNREACHABLE` | İstenen boyuta inilemedi | Daha büyük bir hedef seç |
| `PDF_PASSWORD_WRONG` | Parola yanlış | Parolayı yeniden gir |
| `PAGE_OUT_OF_RANGE` | İstenen sayfa belgede yok | Sayfa aralığını düzelt |
| `TIME_OUT_OF_RANGE` | İstenen zaman kayıtta yok | Dosya pencere açıldıktan sonra değişmiş olabilir |
| `METADATA_UNSUPPORTED` | Dosya türü bu bilgiyi tutamıyor | Önce başka formata çevir |
| `QR_NOT_FOUND` | Görselde QR kod bulunamadı | Kodu daha yakından gösteren bir görsel dene |
| `TOOL_PLAN_INVALID` | Araç ayarları sınırların dışında | Arayüz bunu engellemeli; görülürse hata olarak bildir |
| `SERVICE_CRASHED` | Servis beklenmedik biçimde kapandı, bellek sınırını aştı veya imza denetimini geçmedi | Console.app çökme raporu, imzalar |
| `SERVICE_TIMEOUT` | Süre sınırı aşıldı | Dosya bozuk veya çok büyük olabilir |
| `SERVICE_PROTOCOL_ERROR` | Geçersiz XPC iletisi | Uygulama ve servis aynı derlemeden mi |
| `INTERNAL_ERROR` | Tanınmayan hata | Aynı izdeki son adıma bak, koda özel hata kodu ekle |

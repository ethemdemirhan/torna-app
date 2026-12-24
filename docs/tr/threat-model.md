# Tehdit modeli

[English](../threat-model.md) · **Türkçe**

**Temel varsayım:** Kullanıcının bıraktığı her dosya saldırgan tarafından hazırlanmış olabilir.

## Kapsam

**Korunan varlıklar**

| No | Varlık |
|---|---|
| V1 | Orijinal dosyalar ve kullanıcının diğer dosyaları |
| V2 | Dosya içeriği, OCR metni, belge metadata'sı |
| V3 | Pano içeriği, PDF parolaları |
| V4 | Library kayıtları, bookmark'lar (dosya adı ve yol içerir) |
| V5 | Logların gizliliği ve bütünlüğü |
| V6 | Redact çıktısının geri döndürülemezliği |
| V7 | Uygulama paketi ve derleme zinciri |

**Saldırganlar:** zararlı dosya gönderen kişi (asıl tehdit), aynı kullanıcı hesabında çalışan başka bir uygulama, ele geçirilmiş bir bağımlılık veya CI action'ı, üretilen dosyayı ya da tanılama paketini sonradan alan kişi.

**Kapsam dışı:** root yetkili saldırgan, ele geçirilmiş macOS, Mac'e açık oturumla fiziksel erişim.

## Güven sınırları

```
[Finder / pano / Shelf] ──S1──▶ [Ana uygulama] ──S2──▶ [XPC servisi] ── Apple ayrıştırıcıları
                                   │      ▲               │
                                   │      └──────S3───────┘  (sonuç, ilerleme, log olayı)
                                   ├──S4──▶ [Hedef klasör, diğer uygulamalar]
                                   └──S5──▶ [Log, Library, tanılama paketi]
```

- **S1:** Gelen dosya ve pano güvenilmez.
- **S2:** Servis yalnızca bizim uygulamamızı kabul eder, her isteği yeniden doğrular.
- **S3:** Servis ele geçirilmiş olabilir. Uygulama servisten gelen her şeyi güvenilmez sayar.
- **S4:** Hedef klasör işlem sırasında başkası tarafından değiştirilebilir.
- **S5:** Bu dosyalar dışarı verilebilir.

## Yetkiler

| Süreç | Entitlement | Gerekçe |
|---|---|---|
| Uygulama | `com.apple.security.app-sandbox` | İzolasyon |
| Uygulama | `com.apple.security.files.user-selected.read-write` | Bırakılan dosyayı okumak, seçilen klasöre yazmak |
| Uygulama | `com.apple.security.files.bookmarks.app-scope` | Klasör iznini hatırlamak |
| XPC servisi | `com.apple.security.app-sandbox` | İzolasyon. Dosya yetkisi yok, yalnızca FD alır |

Ağ, Erişilebilirlik, Girdi İzleme, Apple Events ve Hardened Runtime istisnası yoktur. Bu liste dışındaki her entitlement `scripts/verify-bundle.sh` için hatadır.

## STRIDE

Risk, önlem alınmadan önceki değerdir.

| No | Tür | Tehdit | Risk | Önlem | Test |
|---|---|---|---|---|---|
| T01 | Spoofing | Başka süreç XPC servisine bağlanır | Orta | Servis pakete gömülü; her bağlantıda `setCodeSigningRequirement` ile Team ID ve bundle ID denetimi | Farklı imzalı istemci reddedilir |
| T02 | Spoofing | Uzantısı farklı dosya yanlış ayrıştırıcıya gider | Yüksek | İçerikten tür doğrulama, uyuşmazlıkta red | Yanlış uzantı |
| T03 | Spoofing | Dosya adında yön değiştiren veya görünmez Unicode karakterle gerçek uzantı gizlenir | Orta | Çıktı adında kontrol ve yön karakterlerini temizle, uzantıyı katalogdan ver | Ad üretme |
| T04 | Tampering | Dosya denetimle kullanım arasında değişir | Yüksek | Tek açılış, `O_NOFOLLOW`, `fstat`, FD aktarımı, anlık kopya | Yarış testi |
| T05 | Tampering | Sembolik bağ başka dosyaya veya klasöre yönlendirir | Yüksek | Sembolik bağ izlenmez; klasör gezerken atlanır ve bildirilir | Sembolik bağ |
| T06 | Tampering | Arşivdeki `../`, mutlak yol veya bağ dışarı yazar | Yüksek | Belge arşivleri diske açılmaz. Extract aracında ad normalizasyonu ve kök dışına yazma reddi. ZIP'te bağ reddedilir; TAR'da sembolik bağ ve aygıt atlanıp sayısı söylenir, sabit bağ yalnızca arşivdeki dosyaya çözülür | Path traversal |
| T07 | Tampering | Çıktı var olan dosyanın üzerine yazar | Yüksek | `RENAME_EXCL`, desteklenmiyorsa `O_EXCL` | Eşzamanlı aynı ad |
| T08 | Tampering | Orijinal değişir veya silinir | Yüksek | Salt okunur FD. Yazma yolu yalnızca Move'da; birimler arası Move'da kopya doğrulanmadan kaynak silinmez | Önce ve sonra hash |
| T09 | Tampering | Dosya kaynaklı metinle sahte log satırı | Orta | Sabit mesajlar, allowlist, JSON kodlayıcı | Log enjeksiyonu |
| T10 | Tampering | Ele geçirilmiş servis sahte sonuç, log veya başka işin kimliğini gönderir | Orta | Uygulama kimlik, boyut, oran ve şema denetler; iş durumunu yalnızca `Core` belirler | Sahte servis |
| T11 | Repudiation | İş sessizce kaybolur, neden bulunamaz | Orta | Her işe tek sonuç olayı; çökmede uygulama `failed` üretir; düşen kayıt sayacı | Servisi öldürme |
| T12 | Info. disclosure | Log dosya adı, yol, içerik veya parola sızdırır | Yüksek | Alan allowlist'i, ham sistem hatası yasak, `0600`/`0700` | İşaretli değer taraması |
| T13 | Info. disclosure | XXE veya belgedeki uzak kaynak dışarı veri taşır | Yüksek | Ağ yetkisi yok, DOCTYPE içeren OOXML reddi, dış varlık çözümleme kapalı, uzak şablon ve görsel yüklenmez | XXE |
| T14 | Info. disclosure | Film dosyası yerel başka dosyaya başvurur | Orta | `AVAssetReferenceRestrictions.forbidAll` ve her izin `isSelfContained` denetimi; tek başına ilki yetmedi, testte başka dosyanın görüntüsü çıktıya geçti | Dış başvurulu MOV |
| T15 | Info. disclosure | Redact edilen veri katman, küçük önizleme, metadata, derinlik haritası veya ses olarak kalır | Kritik | Pikseli veya ses örneğini değiştir, baştan kodla, yan verileri ve ek izleri taşıma | Görsel, video ve ses Redact |
| T16 | Info. disclosure | Parola yöneticisi içeriği panodan alınır | Yüksek | Yalnızca kullanıcı yapıştırınca, önce türlere bak, gizli işaretliyi reddet | Pano |
| T17 | Info. disclosure | Geçici dosya geride kalır | Orta | `0700` klasör, her sonuçta silme, açılışta temizlik | Çökme sonrası |
| T18 | Info. disclosure | Tanılama paketi veya Library kişisel veri taşır | Orta | Paket önizlemesi; Library paketin dışında, `0600` | Paket içeriği |
| T19 | Info. disclosure | Çıktı GPS gibi metadata'yı fark edilmeden taşır | Orta | Metadata korunur, konum bilgisi varsa kullanıcıya söylenir, Metadata aracıyla temizlenir | Metadata |
| T20 | DoS | Zip bomb, dev piksel boyutu, sonsuz sayfa, varlık şişmesi | Yüksek | Açmadan önce başlık denetimi, akış sırasında sayaç, süre ve bellek gözcüsü | Zip bomb, dev görsel |
| T21 | DoS | Ayrıştırıcı çöker veya takılır | Yüksek | Ayrı süreç, sıralı iş, zaman aşımında süreci bitirme | Çökme ve takılma |
| T22 | DoS | Disk dolar | Orta | Başlamadan yer denetimi, çıktı sınırı, yarım dosyayı silme | Dolu birim |
| T23 | EoP | Ayrıştırıcı açığı kod çalıştırır | Kritik | Yalnızca sandbox yetkili servis, yol ve ağ yok, boşta kalınca kapanma, Hardened Runtime | Paket denetimi |
| T24 | EoP | Zararlı dosya ana uygulamada ayrıştırılır (önizleme, küçük resim) | Yüksek | Uygulama yalnızca servisten gelen boyutu denetlenmiş ham piksel gösterir; tek istisna, serviste doğrulanan medyanın AVPlayer ile oynatılması | Bağımlılık denetimi |
| T25 | EoP | Karantina bilgisi kaybolur, Gatekeeper atlanır | Orta | Klasör izniyle yazılan dosyaya sandbox karantina bilgisini ekliyor; ilişkili dosya (related item) yolunda eklenmedi, bu yol kullanılmayacak. Çıktıda bilginin varlığı denetlenir. Kaynaktaki değeri aynen yazmak mümkün olmadı | Karantina |
| T26 | EoP | Markdown, HTML, EPUB, RTF veya tablo çıktısı etkin içerik taşır | Orta | Kaçışlama, izinli bağlantı şemaları, ham HTML yok; formül gibi başlayan metne CSV'de kesme işareti konur ve söylenir | `javascript:`, formül |
| T27 | Tampering | Bağımlılık, CI veya derleme ele geçirilir | Yüksek | Yalnızca iki kodlayıcı (libwebp, LAME): kaynak depoda, SHA-256 özeti her denetimde karşılaştırılır, yalnızca serviste çalışır, saldırganın dosyasını görmez. SHA'ya sabit action, SBOM, paket denetimi, notarization | CI |

## Sınırlar

Hepsi tek yerde durur: `Limits.swift`. Görsel sınırı ölçüme dayanır: 196 megapiksel için en yüksek bellek 2,4 GB.

| Sınır | Değer |
|---|---|
| Bir işlemde dosya | 500 |
| Görsel | 1 GB, 200 megapiksel |
| PDF | 1 GB, 2.000 sayfa |
| DOCX | 200 MB sıkışık, 1 GB açılmış, 10.000 girdi, 10 MB üstü girdi için 100:1 oran, okunan parça en çok 100 MB |
| TXT, MD, HTML, SVG, CSV, TSV, SRT, VTT | 50 MB |
| Diğer belge ve tablolar | DOCX ile aynı; iç içe geçme ve hücre alanı ayrıca sınırlı |
| ZIP, TAR, GZ | 4 GB sıkışık, 20 GB açılmış, 10.000 dosya, 10 MB üstünde 100:1 oran |
| MKV, WEBM | 12 milyon kare |
| Video, ses | 50 GB, 6 saat; araçlarda en çok 8K (8.192 × 4.320 piksel) |
| İlerleme olmadan süre | 60 saniye, metin belgelerinde 180 saniye, videoda bir kare için 15 saniye |
| Klasörde gezilen öğe | 50.000 |
| Önizleme | En uzun kenar 1.024 piksel; metin 2 MB, DOCX 20 MB, video 2 GB, diğerleri 500 MB |
| Terminal'de açılan klasör | 10 |
| Geçmiş | 50 işlem, işlem başına 50 dosya |
| Servis belleği | 4 GB. Kesin bir işletim sistemi sınırı değil, gözcünün süreci bitirme eşiği |

## Kalan riskler

- ImageIO yarım PNG, JPG, HEIC ve BMP dosyalarını hatasız açıyor. Dosyanın eksik olup olmadığı ayrıca denetleniyor. PNG dışında içerideki bozuk baytlar yakalanamaz.
- Saldırı yüzeyinin büyük bölümü kendi okuyucularımız: RTF, HTML, EPUB, PPTX, PPT, XLSX, XLS, ODS, CSV, SRT, VTT, MKV, WEBM, TAR ve GZ okuyucuları bu projenin kodudur. Hepsi Swift'in sınır denetimli dizileriyle, yalnızca serviste çalışır. Bütün formatlar rastgele bozulmuş dosyalarla denenir (`scripts/damage.sh`) ve bulunanlar düzeltildi. Kapsama ölçen bir fuzzer kullanılmadı.
- HTML, EPUB ve SVG tarayıcıyla açılmaz. Dosyanın gösterdiği hiçbir adres veya dosya yüklenmez, betik ve biçim atılır.
- RTFD bir klasördür. Yalnızca içindeki `TXT.rtf`, bağ izlenmeden açılır; diğer parçaları okunmaz.
- PAGES biçimi belgelenmemiş. Yalnızca Pages'in dosyaya koyduğu önizleme kullanılır, belgenin geri kalanı görülmez.
- AVI, GIF, VP9 ve Opus içeriğini Apple'ın kod çözücüleri işler; VP9 çözücü yalnızca bu içerik için etkinleştirilir.
- Uygulama panodaki veriyi ayrıştırmaz ama AppKit nesneleri üzerinden okur. Pano içeriği işlem bitene kadar `0700` klasörde geçici dosya olarak durur.
- Pano gizliliği, kopyalayan uygulamanın içeriği işaretlemesine bağlıdır. İşaretsiz parola düz metin gibi görünür.
- Bırakılan klasörün izni bütün alt klasörleri kapsar.
- Servis ilerleme bildirerek süre sınırını uzatabilir. Yalnızca artan değer sayılır, bu yüzden en çok 1.000 kez uzatabilir.
- Klasör izni o klasörün bütün alt klasörlerini kapsar. Ana uygulama ele geçirilirse izin verilen klasörlere erişilebilir.
- Apple ayrıştırıcılarındaki bilinmeyen açıklar önlenemez, yalnızca etkisi servisle sınırlanır. Sandbox'tan kaçış açığı bu sınırı aşar.
- Servis 15 saniye boşta kalana kadar yaşar. Bir dosya süreci ele geçirirse o sürede gelen sonraki dosyaları görebilir. Her işten sonra kapatmak macOS'in yeniden başlatma gecikmesi yüzünden kullanılamadı.
- Parola bellekten kesin olarak silinemez; Swift `String` ve sistem kopyaları denetimimiz dışındadır.
- Araç isteği birden çok FD ve en çok 2 MB plan taşır. FD sayısı, dosya türleri ve plan sınırları serviste yeniden denetlenir. Parola istekte en çok 1.000 karakterdir, log alanı yoktur.
- Extract Archive çıktısı kullanıcının klasörüne yabancı dosyalar koyar. Dosyalar çalıştırılabilir yazılmaz ve arşiv karantinalıysa karantina bilgisi zorunludur. Aynı klasörde büyük/küçük harf veya aksan farkıyla çakışan adlar bütün arşivi reddettirir.
- Pikselleştirme ve bulanıklaştırma geri çözülebilir. Varsayılan düz siyahtır, diğerlerinde pencere uyarır.
- Redact dosya adını değiştirmez; addaki bilgi kalır.
- Metadata, ImageIO'nun tanıdığı alanları ve XMP etiketlerini gösterir. Üreticiye özel, tanınmayan bloklar listede görünmeyebilir ama her kayıtta görsel baştan kodlandığı için taşınmaz.
- Geçici dosya silinince SSD üzerindeki verinin fiziksel olarak yok olduğu garanti edilemez. FileVault önerilir.
- AirDrop'ta aktarımı macOS yapar. Dosya kullanıcının isteğiyle cihazdan çıkar. macOS iptal edilen gönderimi de "paylaşıldı" diye bildirdiği için uygulama gönderimin gerçekleştiğini söylemez ve geçmişe yazmaz.
- Move için kaynak klasöre yazma izni gerekir ve bu izin hatırlanır. Dosya adıyla silme arasında çok kısa bir pencere kalır: son denetimden hemen sonra aynı adla konan başka bir dosya silinebilir. macOS, dosyayı FD üzerinden silmeye izin vermiyor.
- Terminal'e yalnızca klasör verilir. Dosya verilseydi Terminal betiği çalıştırırdı.
- Library dosya adı, yol ve salt okunur dosya izni (bookmark) içerir. `0600` dosya aynı kullanıcının sandbox dışındaki süreçlerine karşı koruma sağlamaz, yalnızca macOS'un uygulama verisi koruması vardır.
- Universal Clipboard açıksa yapıştırılan içerik macOS tarafından başka cihazdan getirilebilir.
- T01 önlemi Team ID ister. Farklı imzalı uygulamanın reddedildiği denendi; ad-hoc imzalı derlemede yalnızca kimlik adı denetlenebilir.
- AVPlayer istisnası nedeniyle doğrulanmış medya ana uygulamada da işlenir; doğrulama bir ayrıştırıcı açığını dışlamaz. Oynatıcı dosyayı yolundan açar: denetimden sonra değiştirilen dosya denetlenmeden oynatılır. Kaydedilen sonuç yine serviste, yeni bir kopyadan üretilir.
- Video Redact alanı sabittir, hareket eden nesneyi izlemez. Kullanıcı sonucu izleyip kontrol etmelidir.

## Dayanaklar

NIST SSDF ve OWASP ASVS'nin masaüstüne uyan maddeleri referanstır. Kod, saldırgan gözüyle ve bozuk dosya denemeleriyle projenin içinde incelendi; bağımsız bir denetim yapılmadı. Bu belge bir uygunluk veya sertifika iddiası değildir.

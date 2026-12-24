# Katkı rehberi

[English](../../CONTRIBUTING.md) · **Türkçe**

Yardımınız için teşekkürler. Büyük bir değişiklikten önce lütfen bir issue açın, emeğiniz boşa gitmesin.

## Hata bildirmek

Hata bildirim formunu kullanın. Hata penceresindeki **Hata kodu** ve **İz kimliği**ni ekleyin. **Pencere → Günlüğü Göster → Tanılama Dosyası Oluştur…** ile kaydedilen dosyada dosya adı, yol veya içerik bulunmaz. Özel bir dosyanızı asla eklemeyin.

Güvenlik sorunları issue olarak açılmaz, [güvenlik politikasına](SECURITY.md) bakın.

## Hazırlık

macOS 14 veya sonrası ve Xcode 26 veya sonrası gerekir. Kurulacak başka bir şey yoktur.

| Komut | İş |
|---|---|
| `scripts/build.sh [Debug\|Release]` | `.build/<yapılandırma>` içine derler |
| `scripts/test.sh` | Kaynak kuralları, birim testleri, iki derleme, paket denetimi, servisin gerçek denemesi |
| `scripts/damage.sh [saniye] [format…]` | Rastgele bozulmuş dosyalarla uzun deneme |
| `scripts/analyze.sh`, `scripts/sanitize.sh` | Kodlayıcıların statik çözümlemesi ve bellek denetimi |
| `scripts/trace.sh <traceId>` | Bir işlemin adımlarını gösterir |
| `scripts/package.sh` | `dist/` içine kurulum dosyası, SBOM ve özetler |

Derleme, varsa Apple Development sertifikanızı kullanır, yoksa ad-hoc imzalar. Ad-hoc derleme çalışır, ama uygulama ile servis birbirinin yalnızca adını denetleyebilir, ekibini denetleyemez. macOS klasör izinlerini her derlemeden sonra yeniden sorabilir.

## Kurallar

Bunlar uygulamayı kullananları korur, bu yüzden istisnası yoktur:

- Ağ erişimi, kullanım verisi toplama, indirme veya otomatik güncelleme eklenmez.
- **Taşı** dışında orijinal dosya değiştirilmez. Hiçbir dosyanın üzerine yazılmaz.
- Her dosya saldırgan hazırlamış gibi ele alınır: türü içerikten denetlenir, sınırlar uygulanır, yalnızca serviste okunur.
- Dosya adı, yol, içerik, parola veya pano metni loglanmaz.
- Üzerinde anlaşılmış bir issue olmadan bağımlılık, entitlement veya sistem izni eklenmez.
- `print`, `NSLog`, boş `catch`, `try!` ve force unwrap kullanılmaz. `scripts/lint.sh` bunu denetler.

Kod için:

- Kod, yorum, log ve commit mesajları İngilizcedir.
- Arayüz metinleri `App/Localizable.xcstrings` içine, İngilizce ve Türkçe yazılır.
- Yeni davranış testiyle gelir. Hata düzeltirken önce hatayı yakalayan testi yazın.
- Yeni olay ve hata kodları `docs/logging.md` ile `docs/tr/logging.md` içine eklenir.
- Yeni girdi türü, izin veya süreç `docs/threat-model.md` ile `docs/tr/threat-model.md` dosyalarını değiştirir.

## Pull request

Her pull request tek konulu olsun. `scripts/test.sh` geçmelidir. Neyi elle denediğinizi ve neyi deneyemediğinizi yazın.

Katkınızın [MIT Lisansı](../../LICENSE) ile yayımlanmasını kabul etmiş olursunuz.

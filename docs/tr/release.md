# Yayın

[English](../release.md) · **Türkçe**

Yayın, etiket ve `git push` proje sahibinin onayını ister. Aşağıdaki **üyelik** adımları yapılmadı: ücretli Apple Developer üyeliği gerekir.

## Bu Mac için

`scripts/package.sh` Release derler, paketi denetler ve `dist/` içine `.dmg`, SBOM ve SHA-256 özetlerini koyar. Bu dosya başka Mac'lerde açılmaz, çünkü Apple onayı yoktur.

## Başkaları için, üyelik olmadan

`SIGN_ID=- scripts/package.sh` ad-hoc imzalar. Apple Development sertifikasıyla imzalanmış derlemeyi asla yayımlama: sertifikada geliştiricinin e-posta adresi yazar. Kullanıcılar uygulamaya bir kez **Sistem Ayarları → Gizlilik ve Güvenlik** bölümünden izin verir. Servis bu durumda uygulamanın yalnızca adını denetleyebilir, ekibini denetleyemez ([tehdit modelinde](threat-model.md) T01) ve macOS güncellemeden sonra klasör izinlerini yeniden sorabilir.

## Başkaları için, üyelikle

1. **(üyelik)** Apple Developer Program'a katıl. Xcode → Settings → Accounts → Manage Certificates içinde **Developer ID Application** sertifikası oluştur.
2. **(üyelik)** Notarization kimliğini anahtar zincirine kaydet. Parolayı yalnızca komut sorunca yaz, dosyaya koyma: `xcrun notarytool store-credentials release`
3. `Config/Shared.xcconfig` içindeki sürüm numaralarını artır, `CHANGELOG.md` dosyasını güncelle.
4. `scripts/test.sh`, `scripts/damage.sh 60`, `scripts/analyze.sh`, `scripts/sanitize.sh` ve `scripts/vulnerabilities.sh` geçmeli.
5. Yeni derlemeyi ekranda elle dene: üç çark, her türden bir dönüşüm, birkaç araç, raf, geçmiş ve ayarlar.
6. `SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=release scripts/package.sh`
7. Başka bir kullanıcı hesabında veya Mac'te `.dmg` dosyasını indirerek aç: uyarısız açılmalı, `spctl --assess` geçmeli.

6. adım bu üyelik olmadan sınanamadı. İmza değişince Team ID aynı kalırsa klasör izinleri korunur.

## Yayından sonra

- `scripts/vulnerabilities.sh` düzenli çalışmalı; libwebp veya LAME güncellenirse `Engines/README.md` ve `SHA256SUMS` birlikte değişir.
- LAME servisin içine bağlanır. LGPL, uygulamanın değiştirilmiş bir LAME ile derlenebilmesini ister, bu yüzden her sürümün tam kaynağını yayımla. Lisans metinleri paketin içindedir.
- Güvenlik bildirimleri GitHub üzerinden gelir, bak: [güvenlik politikası](SECURITY.md). Bunun için depo ayarlarında **Private vulnerability reporting** açık olmalı.

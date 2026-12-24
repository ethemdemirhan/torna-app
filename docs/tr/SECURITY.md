# Güvenlik politikası

[English](../../SECURITY.md) · **Türkçe**

## Sorun bildirmek

Lütfen herkese açık bir issue açmayın. Bu deponun GitHub sayfasında **Security → Report a vulnerability** yolunu kullanın. Bildirimi yalnızca proje sahibi okuyabilir.

Bildirimde işe yarayanlar:

- Bir saldırgan bununla ne yapabilir
- Adımlar ve mümkünse sorunu gösteren, özel içerik taşımayan bir dosya
- Uygulamanın ve macOS'in sürümü
- Hata penceresi açıldıysa hata kodu ve iz kimliği

Bu, ücretli ekibi olmayan küçük bir projedir, bu yüzden garanti edilen bir yanıt süresi yoktur. Ayrıntıları yayımlamadan önce lütfen düzeltme için zaman tanıyın.

## Desteklenen sürümler

Güvenlik düzeltmeleri yalnızca en yeni sürüme yapılır. Uygulama ağa bağlanamadığı için kendini güncellemez ve güncelleme denetlemez. GitHub'daki sürümleri izleyin.

## Kapsam

- Uygulamaya veya servisine yabancı kod çalıştıran, sandbox'tan çıkan, başka dosyaları okuyan veya değiştiren bir dosya
- Logda veya dışa aktarılan tanılamada dosya adı, yol, içerik veya parola
- **Gizle** aracının **Düz siyah** yöntemiyle ürettiği sonuçtan geri getirilebilen içerik
- Uygulamanın yaptığı herhangi bir ağ bağlantısı
- Değişen bir orijinal dosya veya üzerine yazılan bir dosya

[Tehdit modeli](threat-model.md) önlemleri ve kalan riskleri listeler. Bağımsız bir güvenlik denetimi yapılmadı.

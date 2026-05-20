# OMR Processor

**OMR Processor**, optik formların okunması, kamera üzerinden canlı olarak hizalanması ve düşük kaliteli/moiré etkili ekran çekimi dahil zorlu koşullarda hatasız sonuç üretmesi için tasarlanmış yüksek performanslı, **Isolate (arka plan iş parçacığı) tabanlı** bir Dart paketidir. Tamamen `opencv_dart` üzerine kuruludur.

## Özellikler

- **Canlı Kamera Hizalama (`OmrEngine`)**:
  - Gelen ham kamera karelerini ayrı bir Isolate üzerinde işleyerek UI'ı dondurmaz.
  - Siyah dikdörtgen referans işaretlerini arar, bulduğunda 4 köşe (`corners`) koordinatlarını döndürür.
  - Canlı netlik (Laplacian Variance) ve aydınlık (Brightness) seviyesi ölçümü yapar.
- **Güçlü Optik Okuyucu (`analyzeOmrSheet`)**:
  - **Affine Mapping:** Büzülmüş veya açılı çekilmiş belgelerde TC Kimlik / Metadata alanlarındaki kaymaları matematiksel olarak düzeltir.
  - **Moiré Düzeltme (MORPH_CLOSE):** Bilgisayar/tablet ekranından çekilen fotoğraflarda kopuk yuvarlak çizgilerini birleştirir.
  - **Akıllı Kümeleme:** Sahte siyah çizgileri (Timing Marks) veya harf etiketlerini yanlışlıkla algılasa bile aralığı en düzenli "5 sütunu" tespit edebilen robust algoritma.
  - **Bağıl Eşikleme (Relative Thresholding):** Sadece dolu olan baloncukları değil, yanındaki boşluklardan veya diğer seçeneklerden belirgin derecede (%30) daha karanlık olan seçenekleri seçer.
- **Kalite Uyarı Sistemi**: 
  - Analiz başarısız olursa veya moiré kaynaklı bulanıklık çok fazlaysa `isLowResolution = true` döndürerek uygulamanızı uyarır.

---

## Kullanım

Paket temelde iki ana bileşenden oluşur: **1) Canlı Kamera (OmrEngine)**, **2) Nihai Analiz (OmrReader)**.

### 1. JSON Şablonunun Yüklenmesi
Sistemin okuyacağı optik formu önceden bir JSON şablonu (Template) olarak tanımlamalısınız.
```dart
import 'package:omr_processor/omr_processor.dart';

final template = OmrTemplate.fromJson(jsonMap);
```

### 2. Canlı Önizleme (Live Alignment)
Kameradan gelen kareleri hızlıca analiz edip, form kameraya düzgün oturdu mu, net mi, aydınlık mı diye kontrol edebilirsiniz.
```dart
// Engine'i başlat (Arka planda Isolate yaratır)
final engine = await OmrEngine.create();

// Gelen sonuçları dinle
engine.resultStream.listen((result) {
  if (result.isAligned) {
    print('Form hizalandı! Köşeler: ${result.corners}');
    print('Bulanıklık: ${result.blurVariance}'); // < 50 ise çok bulanık olabilir (Moiré hariç)
    print('Aydınlık: ${result.brightness}');
  }
});

// Kameradan gelen byte'ları gönder
engine.processFrame(
  bytes: cameraImage.planes[0].bytes,
  width: cameraImage.width,
  height: cameraImage.height,
  bytesPerRow: cameraImage.planes[0].bytesPerRow,
);

// İşiniz bitince
engine.dispose();
```

### 3. Nihai Analiz (High-Quality Scan)
Kullanıcı fotoğrafı çektiğinde (veya siz otomatik capture yaptığınızda), görüntüyü kırpıp bükülmesini düzeltin (Warp Perspective) ve son analizi başlatın.

```dart
// Warp edilmiş (4 köşesinden kırpılıp düzeltilmiş) siyah/beyaz JPEG byte'larını verin
OmrScanResult scanResult = await Isolate.run(() {
  return analyzeOmrSheet(warpedJpgBytes, template);
});

// Eğer sistem görüntüyü anlayamazsa veya ekrandan çekilen moiré çok yüksekse
if (scanResult.isLowResolution) {
  print("Görüntü kalitesi yetersiz! Yeniden çekin.");
} else {
  print("Okunan TC No: ${scanResult.getMetadata('tcno')}");
  print("Doğru okunan cevap sayısı: ${scanResult.answeredCount}");
}
```

## Model Mimarisi

* `OmrTemplate`: JSON'dan dönüştürülmüş sınav kağıdı yapısı (Sütunlar, boşluklar, ID'ler).
* `OmrScanResult`: Çözümlenmiş tüm metadata (TC, Sınıf) ve derslere ait cevap şıkları.
* `QuestionResult`: Her sorunun hangi şıkkının işaretlendiği, birden fazla işaretleme (`multiMark`) var mı, ve aday şıkların doluluk oranları (`fillRatios`).

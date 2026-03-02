# Quick Start: Adding Professional Feature Images

## Current Status
✅ Placeholder images created (basic geometric shapes)
📥 **Action needed**: Replace with professional illustrations

---

## Step-by-Step Guide

### 1. Visit unDraw.co
Open: https://undraw.co/illustrations

### 2. Download Each Illustration

#### A) Merge PDF Image
**Search**: "file bundle" or "documents"  
**Recommended**: "File bundle" illustration  
**URL**: https://undraw.co/illustrations/file_bundle  
**Steps**:
1. Click on the illustration
2. Set color to `#5b65ea` (PDFin primary color)
3. Download as PNG
4. Save as `merge.png` (replace existing file)

#### B) Split PDF Image
**Search**: "split" or "divide"  
**Recommended**: "Split" or "Organizing projects" illustration  
**URL**: https://undraw.co/illustrations/organizing_projects  
**Steps**:
1. Click on the illustration
2. Set color to `#5b65ea`
3. Download as PNG
4. Save as `split.png` (replace existing file)

#### C) Compress PDF Image
**Search**: "compression" or "optimize"  
**Recommended**: "Compressing" or "Data processing" illustration  
**URL**: https://undraw.co/illustrations/data_processing  
**Steps**:
1. Click on the illustration
2. Set color to `#5b65ea`
3. Download as PNG
4. Save as `compress.png` (replace existing file)

#### D) Protect PDF Image
**Search**: "security" or "lock"  
**Recommended**: "Secure files" or "Two factor authentication" illustration  
**URL**: https://undraw.co/illustrations/secure_files  
**Steps**:
1. Click on the illustration
2. Set color to `#5b65ea`
3. Download as PNG
4. Save as `protect.png` (replace existing file)

---

### 3. Resize Images (Optional)
If images are very large:
```bash
# Using ImageMagick (if installed)
cd src/main/resources/images/features
mogrify -resize 200x200 *.png
```

Or use any image editor to resize to approximately 80-200px width.

---

### 4. Test in Application
1. Run the application: `mvn javafx:run`
2. Navigate to Home page
3. Verify all 4 images load correctly
4. Test in both light and dark modes
5. Check image quality and aspect ratio

---

## Alternative: ManyPixels Gallery

If unDraw doesn't have suitable images:

**Visit**: https://www.manypixels.co/gallery  
**Filter**: Free category  
**Search terms**: documents, files, security, optimization  
**Download**: Choose PNG format  
**License**: Free to use without attribution

---

## Quick Reference Table

| Feature | File Name | Recommended unDraw Search | Color |
|---------|-----------|---------------------------|-------|
| Merge PDF | `merge.png` | "file bundle" | #5b65ea |
| Split PDF | `split.png` | "organizing projects" | #5b65ea |
| Compress PDF | `compress.png` | "data processing" | #5b65ea |
| Protect PDF | `protect.png` | "secure files" | #5b65ea |

---

## Image Specifications

**Required**:
- Format: PNG (recommended) or JPG
- Approximate size: 80-200px (JavaFX will scale)
- Aspect ratio: Square or close to square works best

**Optional but recommended**:
- Transparent background (PNG with alpha channel)
- Primary color: #5b65ea to match brand
- Clean, minimalist style
- 2x resolution for retina displays (160x160px)

---

## Troubleshooting

### Images don't appear
- Check file names match exactly (case-sensitive)
- Verify files are in `src/main/resources/images/features/`
- Ensure PNG format (not SVG)
- Check JavaFX console for errors

### Images look pixelated
- Download higher resolution from unDraw
- Ensure PNG (not compressed JPG)
- Try 2x size (160x160px minimum)

### Images too dark in dark mode
- Choose illustrations with lighter elements
- unDraw lets you customize colors - use lighter shades
- Adjust opacity in CSS (already set to 0.9 in dark mode)

---

## License Compliance

✅ **unDraw**: Free to use, no attribution required  
✅ **ManyPixels**: Free tier requires no attribution  
❌ **Freepik/Flaticon**: Free tier requires attribution  
❌ **Storyset**: Free tier requires attribution  

**Current placeholder images**: Created with ImageMagick (open source tool), fully safe for commercial use.

---

## Time Estimate

**Total time**: 10-15 minutes
- Finding images: 5-8 minutes
- Downloading + saving: 3-5 minutes
- Testing: 2 minutes

---

**Need help?** Check the main documentation in `MODERNIZATION_COMPLETE.md`

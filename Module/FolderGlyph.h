#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

/// The shape of an image: what it covers, cropped to its edges and scaled to a small grid.
static BOOL glyphShape(NSImage *image, float out[24 * 24]) {
    enum { side = 96, grid = 24 };
    static unsigned char px[side * side * 4];
    if (image.size.width <= 0 || image.size.height <= 0) return NO;
    memset(px, 0, sizeof px);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(px, side, side, 8, side * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!c) return NO;
    CGFloat k = side / MAX(image.size.width, image.size.height);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
    [image drawInRect:NSMakeRect(0, 0, image.size.width * k, image.size.height * k) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(c);
    int x0 = side, y0 = side, x1 = -1, y1 = -1;
    for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) if (px[(y * side + x) * 4 + 3] > 40) {
        x0 = MIN(x0, x); x1 = MAX(x1, x); y0 = MIN(y0, y); y1 = MAX(y1, y);
    }
    int w = x1 - x0 + 1, h = y1 - y0 + 1;
    if (w < grid || h < grid) return NO;
    for (int j = 0; j < grid; j++) for (int i = 0; i < grid; i++) {
        int ax = x0 + i * w / grid, bx = x0 + (i + 1) * w / grid, ay = y0 + j * h / grid, by = y0 + (j + 1) * h / grid;
        float sum = 0;
        for (int y = ay; y < by; y++) for (int x = ax; x < bx; x++) sum += px[(y * side + x) * 4 + 3];
        out[j * grid + i] = sum / ((bx - ax) * (by - ay));
    }
    return YES;
}

/// How much an image looks like the plain folder symbol, from 0 to 1. Main thread only.
static float folderLikeness(NSImage *image) {
    static float folder[24 * 24], shape[24 * 24];
    static BOOL ready;
    if (!ready) {
        NSImage *symbol = [NSImage imageWithSystemSymbolName:@"folder" accessibilityDescription:nil];
        ready = glyphShape([symbol imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:16 weight:NSFontWeightRegular]], folder);
    }
    if (!ready || !glyphShape(image, shape)) return 0;
    float ab = 0, aa = 0, bb = 0;
    for (int i = 0; i < 24 * 24; i++) { ab += folder[i] * shape[i]; aa += folder[i] * folder[i]; bb += shape[i] * shape[i]; }
    return ab / sqrtf(aa * bb);
}

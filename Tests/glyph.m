// The sidebar shows a folder icon only where Finder shows its plain folder symbol.
#import "../Module/FolderGlyph.h"

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        int bad = 0, n = 0;
        for (NSString *name in @[@"folder", @"folder.badge.person.crop", @"clock", @"person.2", @"shared.with.you", @"trash", @"network", @"globe",
                                 @"laptopcomputer", @"desktopcomputer", @"display", @"internaldrive", @"externaldrive", @"opticaldiscdrive",
                                 @"server.rack", @"icloud", @"gearshape", @"circle", @"circle.fill", @"tag", @"house", @"doc", @"square", @"rectangle"])
            for (NSNumber *size in @[@11, @14, @16, @22]) {
                NSImage *i = [[NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]
                    imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size.doubleValue weight:NSFontWeightRegular]];
                BOOL is = folderLikeness(i) > 0.9, want = [name isEqual:@"folder"];
                n++;
                if (!i || is != want) { bad++; printf("FAIL %s %s: %.2f\n", name.UTF8String, size.stringValue.UTF8String, i ? folderLikeness(i) : -1); }
            }
        NSImage *empty = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        if (folderLikeness(empty) != 0 || folderLikeness([NSImage new]) != 0) { bad++; printf("FAIL empty image\n"); }
        printf("%s: folder symbol, %d checks\n", bad ? "FAIL" : "PASS", n + 2);
        return bad != 0;
    }
}

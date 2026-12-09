#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOBluetooth/IOBluetooth.h>
#import <os/log.h>

typedef NS_ENUM(NSInteger, MicState) { MicUnknown, MicLive, MicMuted };

static id attribute(AXUIElementRef element, CFStringRef name) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, name, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static NSString *buttonLabel(id value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    NSString *text = [[value lowercaseString] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange suffix = [text rangeOfString:@" ("];
    return suffix.location == NSNotFound ? text : [text substringToIndex:suffix.location];
}

static MicState micState(AXUIElementRef element) {
    NSArray *values = @[buttonLabel(attribute(element, kAXTitleAttribute)),
                        buttonLabel(attribute(element, kAXDescriptionAttribute))];
    for (NSString *label in values) {
        if ([@[@"mute mic", @"mute microphone"] containsObject:label]) return MicLive;
        if ([@[@"unmute mic", @"unmute microphone"] containsObject:label]) return MicMuted;
    }
    return MicUnknown;
}

static BOOL endCallButton(AXUIElementRef element) {
    NSArray *labels = @[@"leave", @"leave meeting", @"leave call", @"end call", @"hang up", @"disconnect"];
    return [labels containsObject:buttonLabel(attribute(element, kAXTitleAttribute))] ||
           [labels containsObject:buttonLabel(attribute(element, kAXDescriptionAttribute))];
}

static id findCallMic(AXUIElementRef app) {
    NSArray *windows = attribute(app, kAXWindowsAttribute);
    if (![windows isKindOfClass:NSArray.class]) return nil;
    id match = nil;
    for (id window in windows) {
        NSMutableArray *pending = [NSMutableArray arrayWithObject:window];
        NSUInteger micCount = 0, budget = 1500;
        id windowMic = nil;
        BOOL canLeave = NO;
        while (pending.count && budget--) {
            id node = pending.lastObject;
            [pending removeLastObject];
            AXUIElementRef element = (__bridge AXUIElementRef)node;
            id role = attribute(element, kAXRoleAttribute);
            if ([role isEqual:@"AXButton"]) {
                if (micState(element) != MicUnknown) { windowMic = node; micCount++; }
                if (endCallButton(element)) canLeave = YES;
            }
            NSArray *children = attribute(element, kAXChildrenAttribute);
            if ([children isKindOfClass:NSArray.class]) [pending addObjectsFromArray:children];
        }
        if (!canLeave) continue;
        if (pending.count || micCount > 1 || (match && micCount)) return nil;
        if (micCount == 1) match = windowMic;
    }
    return match;
}

static id teamsElement(void) {
    static id cachedApp;
    static pid_t cachedPID;
    NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.microsoft.teams2"];
    if (apps.count != 1) return nil;
    pid_t pid = apps.firstObject.processIdentifier;
    if (cachedApp && cachedPID == pid) return cachedApp;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.3);
    AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    cachedPID = pid;
    cachedApp = CFBridgingRelease(app);
    return cachedApp;
}

static MicState requestedMicState(const uint8_t *payload, uint32_t size) {
    if (size < 5 || payload[0] != 0xc9 || payload[1] != 1) return MicUnknown;
    const uint8_t keyLength = payload[2];
    // These operation records carry an empty value and no subfields.
    if (size != 5u + keyLength || payload[3 + keyLength] != 0 ||
        payload[4 + keyLength] != 0) return MicUnknown;
    static const char doublePress[] = "keyCustomBtnTwo";
    static const char triplePress[] = "keyCustomBtnThree";
    if (keyLength == sizeof(doublePress) - 1 &&
        memcmp(payload + 3, doublePress, keyLength) == 0) return MicMuted;
    if (keyLength == sizeof(triplePress) - 1 &&
        memcmp(payload + 3, triplePress, keyLength) == 0) return MicLive;
    return MicUnknown;
}

static const uint8_t protocolRequest[] = {0x00, 0x00};
static const uint8_t enableOperationEvents[] = {0xc4, 0x01, 0x00};

static BOOL sendFrame(IOBluetoothRFCOMMChannel *channel, uint8_t type, uint8_t sequence,
                      const uint8_t *payload, uint8_t length) {
    if (length > 3) return NO;
    uint8_t body[10] = {type, sequence, 0, 0, 0, length};
    if (length) memcpy(body + 6, payload, length);
    uint8_t count = 7 + length;
    for (int i = 0; i < count - 1; i++) body[count - 1] += body[i];
    uint8_t wire[22] = {0x3e};
    unsigned index = 1;
    for (int i = 0; i < count; i++) {
        if (body[i] >= 0x3c && body[i] <= 0x3e) {
            wire[index++] = 0x3d;
            wire[index++] = body[i] & 0xef;
        } else {
            wire[index++] = body[i];
        }
    }
    wire[index++] = 0x3c;
    return [channel writeSync:wire length:index] == kIOReturnSuccess;
}

static IOBluetoothDevice *connectedXM5(void) {
    IOBluetoothDevice *match = nil;
    for (IOBluetoothDevice *device in IOBluetoothDevice.pairedDevices) {
        if (!device.isConnected || ![[device.name uppercaseString] containsString:@"WH-1000XM5"]) continue;
        if (match) return nil;
        match = device;
    }
    return match;
}

@interface Bridge : NSObject <NSApplicationDelegate, IOBluetoothRFCOMMChannelDelegate>
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic, strong) NSMenuItem *status;
@property(nonatomic, strong) NSMenuItem *enableItem;
@property(nonatomic, strong) IOBluetoothRFCOMMChannel *channel;
@property(nonatomic, strong) NSMutableData *frame;
@property(nonatomic, strong) NSTimer *reconnect;
@property(nonatomic, strong) NSTimer *connectionWatch;
@property(nonatomic, strong) IOBluetoothDevice *watchDevice;
@property(nonatomic) BOOL autoEnableAttempted;
@property(nonatomic) BOOL operationRequestSent, operationEventsReady;
@property(nonatomic, strong) dispatch_queue_t teamsQueue;
@property(nonatomic) BOOL collecting, escaped, enabled, pending;
@property(nonatomic) NSTimeInterval connectedAt;
@end

@implementation Bridge

- (void)report:(NSString *)text {
    self.status.title = text;
    self.item.button.toolTip = text;
    os_log_info(OS_LOG_DEFAULT, "XM5 Teams Mute: %{public}@", text);
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.frame = [NSMutableData data];
    self.teamsQueue = dispatch_queue_create("local.xm5teamsmute.accessibility", DISPATCH_QUEUE_SERIAL);
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.item.button.image = [NSImage imageWithSystemSymbolName:@"mic" accessibilityDescription:@"XM5 Teams Mute"];
    NSMenu *menu = [NSMenu new];
    self.status = [[NSMenuItem alloc] initWithTitle:@"Paused" action:nil keyEquivalent:@""];
    [menu addItem:self.status];
    self.enableItem = [menu addItemWithTitle:@"Enable NC/AMB mapping" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.enableItem.target = self;
    NSMenuItem *access = [menu addItemWithTitle:@"Accessibility permission…" action:@selector(requestAccess:) keyEquivalent:@""];
    access.target = self;
    NSMenuItem *quit = [menu addItemWithTitle:@"Quit XM5 Teams Mute" action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    self.item.menu = menu;
    NSArray *arguments = NSProcessInfo.processInfo.arguments;
    if ([arguments containsObject:@"--request-access"]) [self requestAccess:nil];
    if ([arguments containsObject:@"--xm5-auto"]) {
        self.watchDevice = connectedXM5();
        if (!self.watchDevice) { [NSApp terminate:nil]; return; }
        self.connectionWatch = [NSTimer scheduledTimerWithTimeInterval:2 target:self
            selector:@selector(checkConnection:) userInfo:nil repeats:YES];
        [self checkConnection:nil];
    }
}

- (void)checkConnection:(NSTimer *)timer {
    if (!self.watchDevice.isConnected) {
        [self report:@"XM5 disconnected · Quitting"];
        [NSApp terminate:nil];
        return;
    }
    if (self.autoEnableAttempted) return;
    if (!AXIsProcessTrusted()) {
        if (![self.status.title isEqualToString:@"Allow XM5 Teams Mute in Accessibility"]) {
            [self report:@"Allow XM5 Teams Mute in Accessibility"];
        }
        return;
    }
    self.autoEnableAttempted = YES;
    if (!self.enabled) [self toggleEnabled:nil];
}

- (void)requestAccess:(id)sender {
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES})) {
        [self report:self.enabled ? @"NC/AMB mapping enabled" : @"Accessibility available · Paused"];
    } else {
        [self report:@"Allow XM5 Teams Mute in Accessibility"];
    }
}

- (void)toggleEnabled:(id)sender {
    if (!self.enabled && !AXIsProcessTrusted()) { [self requestAccess:nil]; return; }
    self.enabled = !self.enabled;
    self.enableItem.title = self.enabled ? @"Pause NC/AMB mapping" : @"Enable NC/AMB mapping";
    if (!self.enabled) {
        [self.reconnect invalidate];
        self.reconnect = nil;
        [self.channel closeChannel];
        self.channel = nil;
        [self report:@"Paused"];
        return;
    }
    self.reconnect = [NSTimer scheduledTimerWithTimeInterval:6 target:self selector:@selector(connectIfNeeded:) userInfo:nil repeats:YES];
    [self connectIfNeeded:nil];
}

- (void)connectIfNeeded:(NSTimer *)timer {
    if (!self.enabled) return;
    if (self.channel) {
        if (self.operationEventsReady || NSProcessInfo.processInfo.systemUptime - self.connectedAt < 5) return;
        IOBluetoothRFCOMMChannel *stalled = self.channel;
        self.channel = nil;
        [stalled closeChannel];
        [self report:@"Sony event setup timed out · Retrying"];
    }
    IOBluetoothDevice *device = connectedXM5();
    if (!device) { [self report:@"Waiting for the WH-1000XM5"]; return; }
    uuid_t bytes;
    [[[NSUUID alloc] initWithUUIDString:@"956C7B26-D49A-4BA8-B03F-B17D393CB6E2"] getUUIDBytes:bytes];
    IOBluetoothSDPUUID *uuid = [IOBluetoothSDPUUID uuidWithBytes:bytes length:16];
    IOBluetoothSDPServiceRecord *record = [device getServiceRecordForUUID:uuid];
    BluetoothRFCOMMChannelID channelID = 0;
    if (!record || [record getRFCOMMChannelID:&channelID] != kIOReturnSuccess) {
        [device performSDPQuery:nil uuids:@[uuid]];
        [self report:@"Looking up the Sony control service"];
        return;
    }
    IOBluetoothRFCOMMChannel *channel = nil;
    IOReturn error = [device openRFCOMMChannelSync:&channel withChannelID:channelID delegate:self];
    if (error != kIOReturnSuccess || !channel) { [self report:@"Sony control connection unavailable · Retrying"]; return; }
    self.channel = channel;
    self.connectedAt = NSProcessInfo.processInfo.systemUptime;
    self.collecting = NO;
    self.operationRequestSent = NO;
    self.operationEventsReady = NO;
    if (!sendFrame(channel, 0x0c, 0, protocolRequest, sizeof(protocolRequest))) {
        self.channel = nil;
        [channel closeChannel];
        [self report:@"Sony handshake failed · Retrying"];
        return;
    }
    [self report:@"XM5 connected · Starting button reporting"];
}

- (void)rfcommChannelClosed:(IOBluetoothRFCOMMChannel *)channel {
    if (self.channel == channel) {
        self.channel = nil;
        if (self.enabled) [self report:@"XM5 disconnected · Waiting to reconnect"];
    }
}

- (void)handleRequest:(MicState)requested {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!self.enabled || self.pending || now - self.connectedAt < 2) return;
    IOBluetoothRFCOMMChannel *channel = self.channel;
    if (!AXIsProcessTrusted()) { [self report:@"Accessibility permission required"]; return; }
    self.pending = YES;
    [self report:requested == MicMuted ? @"NC/AMB double press · Mute" : @"NC/AMB triple press · Unmute"];
    dispatch_async(self.teamsQueue, ^{
        id app = teamsElement();
        id button = app ? findCallMic((__bridge AXUIElementRef)app) : nil;
        if (!button) { [self finish:@"No single Teams call mic control found"]; return; }
        AXUIElementRef element = (__bridge AXUIElementRef)button;
        MicState before = micState(element);
        id enabled = attribute(element, kAXEnabledAttribute);
        if (before == MicUnknown || ![enabled isEqual:@YES]) { [self finish:@"Teams mic control unavailable"]; return; }
        if (before == requested) {
            [self finish:requested == MicMuted ? @"Teams mic already muted" : @"Teams mic already live"];
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.enabled || self.channel != channel) { self.pending = NO; return; }
            [self pressMicButton:button previousState:before];
        });
    });
}

- (void)pressMicButton:(id)button previousState:(MicState)before {
    AXUIElementRef element = (__bridge AXUIElementRef)button;
    if (micState(element) != before) { [self finish:@"Teams mic changed before press · Skipped"]; return; }
    AXError error = AXUIElementPerformAction(element, kAXPressAction);
    if (error != kAXErrorSuccess && error != kAXErrorCannotComplete) {
        [self finish:@"Teams could not press its mic button"];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 550 * NSEC_PER_MSEC), self.teamsQueue, ^{
        id app = teamsElement();
        id current = app ? findCallMic((__bridge AXUIElementRef)app) : nil;
        MicState after = current ? micState((__bridge AXUIElementRef)current) : MicUnknown;
        NSString *result = @"Teams mic change could not be confirmed";
        if (after != MicUnknown && after != before) result = after == MicMuted ? @"Teams mic muted" : @"Teams mic live";
        [self finish:result];
    });
}

- (void)finish:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.pending = NO;
        if (self.enabled) [self report:message];
    });
}

- (void)handleFrameOn:(IOBluetoothRFCOMMChannel *)channel {
    NSData *frame = [self.frame copy];
    const uint8_t *bytes = frame.bytes;
    NSUInteger count = frame.length;
    if (count < 7) return;
    uint32_t length = ((uint32_t)bytes[2] << 24) | ((uint32_t)bytes[3] << 16)
                    | ((uint32_t)bytes[4] << 8) | bytes[5];
    if (length != count - 7) return;
    uint8_t checksum = 0;
    for (NSUInteger index = 0; index < count - 1; index++) checksum += bytes[index];
    if (checksum != bytes[count - 1]) return;
    if (bytes[0] == 0x01 && length == 0 && bytes[1] <= 1) {
        [self acceptSetupAcknowledgement:bytes[1] channel:channel];
        return;
    }
    if (bytes[0] != 0x0c && bytes[0] != 0x0e) return;
    if (!sendFrame(channel, 0x01, 1 - (bytes[1] & 1), NULL, 0)) return;
    if (!self.operationEventsReady) return;
    MicState requested = requestedMicState(bytes + 6, length);
    if (requested != MicUnknown) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.channel == channel) [self handleRequest:requested];
        });
    }
}

- (void)acceptSetupAcknowledgement:(uint8_t)sequence channel:(IOBluetoothRFCOMMChannel *)channel {
    if (self.channel != channel || self.operationEventsReady) return;
    if (!self.operationRequestSent) {
        self.operationRequestSent = sendFrame(channel, 0x0c, sequence,
            enableOperationEvents, sizeof(enableOperationEvents));
        return;
    }
    self.operationEventsReady = YES;
    self.connectedAt = NSProcessInfo.processInfo.systemUptime;
    [self report:@"XM5 connected · NC/AMB mapping enabled"];
}

- (void)rfcommChannelData:(IOBluetoothRFCOMMChannel *)channel data:(void *)pointer length:(size_t)length {
    const uint8_t *bytes = pointer;
    for (size_t i = 0; i < length; i++) {
        uint8_t byte = bytes[i];
        if (byte == 0x3e) {
            self.collecting = YES;
            self.escaped = NO;
            [self.frame setLength:0];
        } else if (self.collecting && byte == 0x3c) {
            self.collecting = NO;
            [self handleFrameOn:channel];
        } else if (self.collecting && self.escaped) {
            byte |= 0x10;
            [self.frame appendBytes:&byte length:1];
            self.escaped = NO;
        } else if (self.collecting && byte == 0x3d) {
            self.escaped = YES;
        } else if (self.collecting && self.frame.length < 4096) {
            [self.frame appendBytes:&byte length:1];
        }
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.connectionWatch invalidate];
    [self.reconnect invalidate];
    [self.channel closeChannel];
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        Bridge *bridge = [Bridge new];
        app.delegate = bridge;
        [app run];
    }
    return 0;
}

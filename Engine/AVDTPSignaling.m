#import "AVDTPSignaling.h"
#import "A2DPProtocol.h"

// First version with GET_ALL_CAPABILITIES (AVDTP 1.3 §8.8)
static const uint16_t kGetAllCapabilitiesVersion = 0x0103;

// Lengths follow the fixed format of each AVDTP signal (structs such as seid_req / delay_req / stream_rej / conf_rej in BlueZ
// avdtp.c); variable-length messages run to the end
size_t AVDTPMessageLength(const uint8_t *bytes, size_t available) {
    if (available < 2 || ((bytes[0] >> 2) & 0x03) != kPktSingle) return available;
    uint8_t messageType = bytes[0] & 0x03;
    uint8_t signal = bytes[1] & 0x3F;
    size_t length = available;
    switch (messageType) {
        case kMsgCommand:
            // Signal ID 0 is not a command and has no parameters: only the header (the Ruark MR1 sends 10 00, then 13 00 01)
            if (signal == kSigDiscover || signal == 0) length = 2;
            else if (signal == kSigDelayReport) length = 5;
            else if (signal != kSigSetConfiguration && signal != kSigReconfigure && signal != kSigSecurityControl) length = 3;
            break;
        case kMsgAccept:
            if (signal != kSigDiscover && signal != kSigGetCapabilities && signal != kSigGetAllCapabilities &&
                signal != kSigGetConfiguration && signal != kSigSecurityControl) length = 2;
            break;
        case kMsgReject:
            length = (signal == kSigSetConfiguration || signal == kSigReconfigure || signal == kSigStart || signal == kSigSuspend) ? 4 : 3;
            break;
        case kMsgGeneralReject:
            length = 2;
            break;
    }
    return MIN(length, available);
}

AVDTPSignalKind AVDTPClassifySignal(uint8_t messageType, uint8_t label, uint8_t signal,
                                    BOOL hasPending, uint8_t pendingLabel, uint8_t pendingSignal) {
    // The Ruark MR1 (AVDTP 1.2, GitHub issue #19, 2026-12-21) answers GET_ALL_CAPABILITIES 10 0C 14 with 10 00, a command with
    // signal ID 0, and after our general reject of that with the reject 13 00 01. Only this command and only signal ID 0: the
    // peer's own commands may carry the same label as ours, and other commands get stray rejects (WH-1000XM4, below)
    if (hasPending && pendingSignal == kSigGetAllCapabilities && label == pendingLabel && signal == 0 && messageType != kMsgAccept) {
        return AVDTPSignalKindMalformedGetAllCapabilitiesReject;
    }
    if (messageType == kMsgCommand) return AVDTPSignalKindCommand;
    // A response must match both the command's label and its signal (observed: WH-1000XM4 answers OPEN with a reject carrying
    // signal ID DISCOVER first, then the OPEN reject); a general reject only the label
    if (!hasPending || label != pendingLabel || (messageType != kMsgGeneralReject && signal != pendingSignal)) {
        return AVDTPSignalKindUnmatchedResponse;
    }
    switch (messageType) {
        case kMsgAccept: return AVDTPSignalKindAccept;
        case kMsgGeneralReject: return AVDTPSignalKindGeneralReject;
        default: return AVDTPSignalKindReject;
    }
}

BOOL AVDTPVersionPrefersGetCapabilities(uint16_t version) {
    return version > 0 && version < kGetAllCapabilitiesVersion;
}

// The elements of an SDP sequence; nil for anything else
static NSArray *SequenceElements(id element) {
    if (![element isKindOfClass:[IOBluetoothSDPDataElement class]]) return nil;
    if ([element getTypeDescriptor] != kBluetoothSDPDataElementTypeDataElementSequence) return nil;
    NSArray *elements = [element getArrayValue];
    return [elements isKindOfClass:[NSArray class]] ? elements : nil;
}

uint16_t AVDTPVersionFromProtocolDescriptorList(IOBluetoothSDPDataElement *list) {
    IOBluetoothSDPUUID *avdtp = [IOBluetoothSDPUUID uuid16:kBluetoothSDPUUID16AVDTP];
    for (id protocol in SequenceElements(list)) {
        NSArray *fields = SequenceElements(protocol);
        if (fields.count < 2) continue;
        IOBluetoothSDPDataElement *identifier = fields[0];
        IOBluetoothSDPDataElement *version = fields[1];
        if (![identifier isKindOfClass:[IOBluetoothSDPDataElement class]] || ![version isKindOfClass:[IOBluetoothSDPDataElement class]]) continue;
        if ([identifier getTypeDescriptor] != kBluetoothSDPDataElementTypeUUID) continue;
        IOBluetoothSDPUUID *uuid = [identifier getUUIDValue];
        if (!uuid || ![avdtp isEqualToUUID:uuid]) continue;
        if ([version getTypeDescriptor] != kBluetoothSDPDataElementTypeUnsignedInt) return 0;
        NSNumber *number = [version getNumberValue];
        if (![number isKindOfClass:[NSNumber class]] || number.unsignedLongLongValue > UINT16_MAX) return 0;
        return number.unsignedShortValue;
    }
    return 0;
}

uint16_t AVDTPCachedSinkVersion(IOBluetoothDevice *device) {
    IOBluetoothSDPUUID *sink = [IOBluetoothSDPUUID uuid16:kBluetoothSDPUUID16ServiceClassAudioSink];
    NSArray *services = device.services;
    if (!sink || ![services isKindOfClass:[NSArray class]]) return 0;
    for (IOBluetoothSDPServiceRecord *record in services) {
        if (![record isKindOfClass:[IOBluetoothSDPServiceRecord class]] || ![record matchesUUIDArray:@[sink]]) continue;
        uint16_t version = AVDTPVersionFromProtocolDescriptorList([record getAttributeDataElement:kBluetoothSDPAttributeIdentifierProtocolDescriptorList]);
        if (version) return version;
    }
    return 0;
}

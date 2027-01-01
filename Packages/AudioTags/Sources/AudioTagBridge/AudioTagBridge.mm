// Adapted from NeoDizzy's tag bridge (GPL-3.0), limited to downloaded MP3/FLAC.
#import <Foundation/Foundation.h>
#include "AudioTagBridge.h"
#include <taglib/tfilestream.h>
#include <taglib/tpropertymap.h>
#include <taglib/tvariant.h>
#include <taglib/mpegfile.h>
#include <taglib/flacfile.h>
#include <taglib/flacpicture.h>
#include <taglib/attachedpictureframe.h>
#include <taglib/id3v2tag.h>
#include <memory>
#include <cstring>

using namespace TagLib;

static char *result(NSDictionary *value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    if (!data) return nullptr;
    size_t len = data.length;
    char *buffer = (char *)malloc(len + 1);
    if (!buffer) return nullptr;
    if (len > 0) memcpy(buffer, data.bytes, len);
    buffer[len] = '\0';
    return buffer;
}
static char *failure(NSString *message) { return result(@{@"error": message ?: @"未知错误"}); }
static NSString *text(const String &value) {
    const char *cstr = value.toCString(true);
    return cstr ? ([NSString stringWithUTF8String:cstr] ?: @"") : @"";
}
static String tag(NSString *value) {
    if (![value isKindOfClass:NSString.class]) return String();
    const char *utf8 = value.UTF8String;
    return utf8 ? String(utf8, String::UTF8) : String();
}
static NSArray *fields() {
    static NSArray *kFields = @[
        @"TITLE", @"ARTIST", @"ALBUM", @"ALBUMARTIST",
        @"TRACKNUMBER", @"DISCNUMBER", @"LYRICS",
        @"NEOMUSIC_SOURCE", @"NEOMUSIC_OWNER_ID", @"NEOMUSIC_SONG_ID"
    ];
    return kFields;
}

static std::unique_ptr<TagLib::File> openFile(FileStream &stream, const char *path) {
    if (!path || path[0] == '\0') return nullptr;
    NSString *nsPath = [NSString stringWithUTF8String:path];
    if (!nsPath) return nullptr;
    NSString *ext = [nsPath.pathExtension lowercaseString];
    if ([ext isEqualToString:@"flac"]) return std::make_unique<FLAC::File>(&stream);
    if ([ext isEqualToString:@"mp3"]) return std::make_unique<MPEG::File>(&stream);
    return nullptr;
}
static bool valid(const std::unique_ptr<TagLib::File> &file) {
    if (!file || !file->isValid() || !file->audioProperties()) return false;
    const auto *props = file->audioProperties();
    if (props->lengthInMilliseconds() > 0) return true;
    if (dynamic_cast<FLAC::File *>(file.get()) != nullptr) {
        return props->sampleRate() > 0 && props->channels() > 0;
    }
    return false;
}
static int frontCover(const List<VariantMap> &pictures) {
    int index = 0;
    for (const auto &picture : pictures) {
        if (picture.contains("pictureType") && picture["pictureType"].toString() == "Front Cover") return index;
        ++index;
    }
    return pictures.isEmpty() ? -1 : 0;
}

static char *readTagsInternal(const char *path, uint8_t **coverOut, size_t *coverLengthOut, BOOL includeBase64) {
    @autoreleasepool {
        @try {
            try {
                if (coverOut) *coverOut = nullptr;
                if (coverLengthOut) *coverLengthOut = 0;
                if (!path || path[0] == '\0') return failure(@"音频文件路径无效。");
                FileStream stream(path, true);
                auto file = openFile(stream, path);
                if (!valid(file)) return failure(@"音频文件损坏或格式不受支持。");
                auto properties = file->properties();
                NSMutableDictionary *values = [NSMutableDictionary dictionaryWithCapacity:7];
                for (NSString *key in fields()) {
                    NSMutableArray *strings = [NSMutableArray array];
                    const auto keyTag = tag(key);
                    if (properties.contains(keyTag)) {
                        for (const auto &value : properties[keyTag]) [strings addObject:text(value)];
                    }
                    values[key] = strings;
                }
                auto pictures = file->complexProperties("PICTURE");
                int index = frontCover(pictures);
                const bool hasValidPicture = index >= 0 && (size_t)index < pictures.size() && pictures[index].contains("data");
                if (includeBase64) {
                    NSString *cover = @"";
                    if (hasValidPicture) {
                        auto bytes = pictures[index]["data"].toByteVector();
                        if (bytes.size() > 0 && bytes.size() <= 20 * 1024 * 1024 && bytes.data() != nullptr) {
                            cover = [[NSData dataWithBytesNoCopy:(void *)bytes.data() length:bytes.size() freeWhenDone:NO] base64EncodedStringWithOptions:0] ?: @"";
                        }
                    }
                    return result(@{@"values": values, @"cover": cover});
                }
                if (hasValidPicture && coverOut && coverLengthOut) {
                    auto bytes = pictures[index]["data"].toByteVector();
                    if (bytes.size() > 0 && bytes.size() <= 20 * 1024 * 1024 && bytes.data() != nullptr) {
                        uint8_t *copy = (uint8_t *)malloc(bytes.size());
                        if (copy) {
                            memcpy(copy, bytes.data(), bytes.size());
                            *coverOut = copy;
                            *coverLengthOut = bytes.size();
                        }
                    }
                }
                return result(@{@"values": values});
            } catch (...) {
                return failure(@"读取音频标签失败。");
            }
        } @catch (NSException *) {
            return failure(@"读取音频标签失败。");
        }
    }
}

extern "C" char *NMTagRead(const char *path) {
    return readTagsInternal(path, nullptr, nullptr, YES);
}

extern "C" char *NMTagReadBinary(const char *path, uint8_t **coverOut, size_t *coverLengthOut) {
    return readTagsInternal(path, coverOut, coverLengthOut, NO);
}

static char *writeTagsInternal(const char *path, const char *json, const uint8_t *coverData, size_t coverLength, const char *coverMime) {
    @autoreleasepool {
        @try {
            try {
                if (!path || path[0] == '\0' || !json) return failure(@"音频标签数据无效。");
                FileStream stream(path);
                auto file = openFile(stream, path);
                if (!valid(file) || stream.readOnly()) return failure(@"此音频不可写或文件已损坏。");
                NSData *jsonData = [NSData dataWithBytesNoCopy:(void *)json length:strlen(json) freeWhenDone:NO];
                id parsed = jsonData ? [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil] : nil;
                if (![parsed isKindOfClass:NSDictionary.class]) return failure(@"音频标签数据无效。");
                NSDictionary *input = (NSDictionary *)parsed;
                NSDictionary *values = input[@"values"];
                if (![values isKindOfClass:NSDictionary.class]) return failure(@"音频标签数据无效。");
                auto properties = file->properties();
                for (NSString *key in fields()) {
                    id rawArray = values[key];
                    if (!rawArray || rawArray == [NSNull null]) continue;
                    if (![rawArray isKindOfClass:NSArray.class]) return failure(@"音频标签数据无效。");
                    NSArray *array = (NSArray *)rawArray;
                    properties.erase(tag(key));
                    StringList strings;
                    for (id item in array) {
                        if ([item isKindOfClass:NSString.class]) strings.append(tag((NSString *)item));
                    }
                    if (!strings.isEmpty()) properties.insert(tag(key), strings);
                }
                auto rejected = file->setProperties(properties);
                for (NSString *key in fields()) {
                    if (values[key] && values[key] != [NSNull null] && rejected.contains(tag(key))) {
                        return failure(@"此格式无法保存所需音频标签。");
                    }
                }
                const char *rawCoverPtr = nullptr;
                unsigned int rawCoverLen = 0;
                NSData *decodedBase64 = nil;
                NSString *mimeStr = nil;
                if (coverData && coverLength > 0) {
                    if (coverLength > 20 * 1024 * 1024) return failure(@"封面数据无效。");
                    rawCoverPtr = (const char *)coverData;
                    rawCoverLen = (unsigned int)coverLength;
                    mimeStr = coverMime ? ([NSString stringWithUTF8String:coverMime] ?: @"image/jpeg") : @"image/jpeg";
                } else if ([input[@"cover"] isKindOfClass:NSString.class]) {
                    NSString *encoded = (NSString *)input[@"cover"];
                    decodedBase64 = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
                    if (!decodedBase64.length || decodedBase64.length > 20 * 1024 * 1024) return failure(@"封面数据无效。");
                    rawCoverPtr = (const char *)decodedBase64.bytes;
                    rawCoverLen = (unsigned int)decodedBase64.length;
                    mimeStr = [input[@"mime"] isKindOfClass:NSString.class] ? (NSString *)input[@"mime"] : @"image/jpeg";
                }
                if (rawCoverPtr && rawCoverLen > 0) {
                    const ByteVector bytes(rawCoverPtr, rawCoverLen);
                    const auto mime = tag(mimeStr ?: @"image/jpeg");
                    if (auto *flac = dynamic_cast<FLAC::File *>(file.get())) {
                        const List<FLAC::Picture *> existingPictures(flac->pictureList());
                        for (auto *picture : existingPictures) {
                            if (picture && (picture->type() == FLAC::Picture::FrontCover || picture->type() == FLAC::Picture::Other)) {
                                flac->removePicture(picture);
                            }
                        }
                        auto picture = std::make_unique<FLAC::Picture>();
                        picture->setType(FLAC::Picture::FrontCover);
                        picture->setData(bytes);
                        picture->setMimeType(mime);
                        flac->addPicture(picture.release());
                    } else if (auto *mpeg = dynamic_cast<MPEG::File *>(file.get())) {
                        auto *id3 = mpeg->ID3v2Tag(true);
                        if (!id3) return failure(@"此音频不可写或标签已损坏。");
                        const ID3v2::FrameList frames(id3->frameList("APIC"));
                        for (auto *frame : frames) {
                            auto *picture = frame ? dynamic_cast<ID3v2::AttachedPictureFrame *>(frame) : nullptr;
                            if (picture && (picture->type() == ID3v2::AttachedPictureFrame::FrontCover || picture->type() == ID3v2::AttachedPictureFrame::Other)) {
                                id3->removeFrame(frame);
                            }
                        }
                        auto picture = std::make_unique<ID3v2::AttachedPictureFrame>();
                        picture->setType(ID3v2::AttachedPictureFrame::FrontCover);
                        picture->setPicture(bytes);
                        picture->setMimeType(mime);
                        id3->addFrame(picture.release());
                    }
                }
                if (!file->save()) return failure(@"保存标签失败，请检查文件权限和剩余空间。");
                return result(@{@"ok": @YES});
            } catch (...) {
                return failure(@"写入音频标签失败。");
            }
        } @catch (NSException *) {
            return failure(@"写入音频标签失败。");
        }
    }
}

extern "C" char *NMTagWrite(const char *path, const char *json) {
    return writeTagsInternal(path, json, nullptr, 0, nullptr);
}

extern "C" char *NMTagWriteBinary(const char *path, const char *json, const uint8_t *coverData, size_t coverLength, const char *coverMime) {
    return writeTagsInternal(path, json, coverData, coverLength, coverMime);
}

extern "C" void NMTagFree(char *value) { free(value); }
extern "C" void NMTagFreeBytes(uint8_t *value) { free(value); }

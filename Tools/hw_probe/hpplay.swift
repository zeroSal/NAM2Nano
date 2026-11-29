import AudioToolbox
import CoreAudio
import Foundation
// hpplay <devSubstr> : 1 s silence, then 4 s each: L only, R only, L+R, L-R (1 kHz -20 dBFS)
func devs() -> [AudioDeviceID] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: UInt32 = 0; AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s)
    var ids = [AudioDeviceID](repeating: 0, count: Int(s) / 4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &ids); return ids
}
func name(_ id: AudioDeviceID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var n: Unmanaged<CFString>?; var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    AudioObjectGetPropertyData(id, &a, 0, nil, &s, &n); return (n?.takeRetainedValue() as String?) ?? "?"
}
let sub = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Cuffie"
let amp = CommandLine.arguments.count > 2 ? Float(CommandLine.arguments[2])! : 0.1
guard let dev = devs().first(where: { name($0).contains(sub) }) else { print("no dev"); exit(1) }
var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
var au: AudioUnit?; AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &au); let u = au!
var d = dev; AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, 4)
var f = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
final class S { var n = 0; var amp: Float = 0.1 }
let st = S(); st.amp = amp
var cb = AURenderCallbackStruct(inputProc: { ref, _, _, _, frames, io in
    let s = Unmanaged<S>.fromOpaque(ref).takeUnretainedValue()
    let l = UnsafeMutableAudioBufferListPointer(io!)
    let left = l[0].mData!.assumingMemoryBound(to: Float.self), right = l[1].mData!.assumingMemoryBound(to: Float.self)
    for k in 0..<Int(frames) {
        let t = s.n + k; let seg = t < 48000 ? -1 : (t - 48000) / (48000 * 4)
        let v = s.amp * Float(sin(2 * Double.pi * 1000 * Double(t) / 48000))
        switch seg { case 0: left[k] = v; right[k] = 0; case 1: left[k] = 0; right[k] = v; case 2: left[k] = v; right[k] = v; case 3: left[k] = v; right[k] = -v; default: left[k] = 0; right[k] = 0 }
    }
    s.n += Int(frames); return noErr
}, inputProcRefCon: Unmanaged.passUnretained(st).toOpaque())
AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
AudioUnitInitialize(u); AudioOutputUnitStart(u)
print("playing on", name(dev)); fflush(stdout)
Thread.sleep(forTimeInterval: 17.5)
AudioOutputUnitStop(u)

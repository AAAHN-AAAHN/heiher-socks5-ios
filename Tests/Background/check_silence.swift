// What the app assumes about its WAV file, asked from Apple's frameworks on macOS.
import AVFoundation

let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[1]))
let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
try file.read(into: buffer)
precondition(buffer.frameLength == 400 && buffer.format.sampleRate == 8000 && buffer.format.channelCount == 1)
let samples = buffer.floatChannelData![0]
for index in 0..<Int(buffer.frameLength) { precondition(samples[index].bitPattern == 0) }
precondition(AVFileType.wav.rawValue == "com.microsoft.waveform-audio", "The type hint of the player")
print("PASS: Silence.wav is decoded as 50 ms of exact silence at 8 kHz, mono")

"""Regenerate short synthetic fixtures. Requires ffmpeg and mutagen; tests don't."""
from pathlib import Path
import struct, zlib, subprocess
from mutagen.id3 import ID3, TIT2, TPE1, TALB, TXXX, USLT, APIC, TRCK, COMM, TPE2, TCOM, TCON, TDRC, TPOS
from mutagen.aiff import AIFF
from mutagen.flac import FLAC, Picture
from mutagen.mp4 import MP4, MP4Cover
from mutagen.apev2 import APEv2
root = Path(__file__).parent / 'Tags'
root.mkdir(exist_ok=True)
def chunk(kind, data):
    return struct.pack('>I',len(data)) + kind + data + struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR',struct.pack('>2I5B',2,2,8,2,0,0,0)) + chunk(b'IDAT',zlib.compress((b'\0'+bytes([40,100,180])*2)*2)) + chunk(b'IEND',b'')
(root / 'cover.png').write_bytes(png)
subprocess.run(['ffmpeg','-v','error','-y','-i',str(root/'cover.png'),'-frames:v','1',str(root/'cover.jpg')],check=True)
for name, codec, ext in [('id3v3','libmp3lame','mp3'),('id3v4','libmp3lame','mp3'),('vorbis','flac','flac'),('aac','aac','m4a'),('alac','alac','m4a')]:
    path = root / f'{name}.{ext}'
    subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=frequency=440:duration=0.2','-c:a',codec,str(path)],check=True)
    if ext == 'mp3':
        tags = ID3(path)
        tags.add(TIT2(encoding=3,text=['Original']))
        tags.add(TPE1(encoding=3,text=['Artist A','Artist B']))
        tags.add(TALB(encoding=3,text=['Album']))
        tags.add(TRCK(encoding=3,text=['2/12']))
        tags.add(TXXX(encoding=3,desc='REPLAYGAIN_TRACK_GAIN',text=['-3.0 dB']))
        tags.add(TXXX(encoding=3,desc='CUSTOM_KEEP',text=['untouched']))
        tags.add(COMM(encoding=3,lang='eng',desc='',text=['Comment']))
        tags.add(USLT(encoding=3,lang='eng',desc='',text='Lyrics'))
        for kind in [3,4]: tags.add(APIC(encoding=3,mime='image/png',type=kind,desc=f'Image {kind}',data=png))
        tags.save(path,v1=2,v2_version=3 if name=='id3v3' else 4,v23_sep=None)
        # Coexisting APE tags exercise selective updates and legacy cleanup.
        ape=APEv2(); ape['Title']='Original'; ape['Track']='2/12'; ape['CUSTOM_APE']='keep'; ape.save(path)
    elif ext == 'flac':
        tags=FLAC(path)
        for key,value in {'title':['Original'],'artist':['Artist A','Artist B'],'album':['Album'],'tracknumber':['2/12'],'lyrics':['Lyrics'],'comment':['Comment'],'REPLAYGAIN_TRACK_GAIN':['-3.0 dB'],'CUSTOM_KEEP':['untouched']}.items(): tags[key]=value
        for kind in [3,4]:
            pic=Picture(); pic.type=kind; pic.mime='image/png'; pic.desc=f'Image {kind}'; pic.width=1; pic.height=1; pic.depth=16; pic.data=png; tags.add_picture(pic)
        tags.save()
    else:
        tags=MP4(path)
        tags.update({'©nam':['Original'],'©ART':['Artist A','Artist B'],'©alb':['Album'],'trkn':[(2,12)],'©lyr':['Lyrics'],'©cmt':['Comment'],'----:com.apple.iTunes:CUSTOM_KEEP':[b'untouched'],'covr':[MP4Cover(png,imageformat=MP4Cover.FORMAT_PNG),MP4Cover(png,imageformat=MP4Cover.FORMAT_PNG)]})
        tags.save()
# Separate multiple lyrics fixture.
import shutil
shutil.copyfile(root/'id3v4.mp3',root/'multiple-lyrics.mp3')
tags=ID3(root/'multiple-lyrics.mp3'); tags.add(USLT(encoding=3,lang='chi',desc='translation',text='另一组歌词')); tags.save(root/'multiple-lyrics.mp3',v2_version=4)

shutil.copyfile(root/'id3v4.mp3',root/'synchronized-lyrics.mp3')
from mutagen.id3 import SYLT
tags=ID3(root/'synchronized-lyrics.mp3'); tags.delall('USLT'); tags.add(SYLT(encoding=3,lang='eng',format=2,type=1,text=[('Synchronized text',1000)])); tags.save(root/'synchronized-lyrics.mp3',v2_version=4)

# Read-only ID3 metadata, with the back cover listed first.
path = root / 'readonly.aiff'
subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=duration=0.2','-c:a','pcm_s16be',str(path)],check=True)
audio = AIFF(path)
audio.add_tags()
for frame, text in [(TIT2,'Original'), (TPE1,'Singer'), (TALB,'Album'), (TPE2,'Band'), (TCOM,'Composer'),
                    (TCON,'Rock'), (TDRC,'2026-01-02'), (TRCK,'2/12'), (TPOS,'1/3')]:
    audio.tags.add(frame(encoding=3, text=[text]))
audio.tags.add(COMM(encoding=3,lang='eng',desc='',text=['Comment']))
audio.tags.add(USLT(encoding=3,lang='eng',desc='',text='Lyrics'))
audio.tags.add(APIC(encoding=3,mime='image/jpeg',type=4,desc='Back',data=(root/'cover.jpg').read_bytes()))
audio.tags.add(APIC(encoding=3,mime='image/png',type=3,desc='Front',data=png))
audio.save()

# Ogg extensions do not determine which codec is in the stream.
import base64
from mutagen.oggvorbis import OggVorbis
from mutagen.oggopus import OggOpus
for filename, codec, reader in [('vorbis.ogg', 'vorbis', OggVorbis), ('opus.opus', 'libopus', OggOpus)]:
    path = root / filename
    subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=0.25',
                    '-ac','2','-c:a',codec,'-strict','experimental','-fflags','+bitexact',str(path)],check=True)
    audio = reader(path)
    audio.update({'TITLE':'Original', 'ARTIST':['Artist A','Artist B'], 'ALBUM':'Album', 'TRACKNUMBER':'2/12',
                  'LYRICS':'Lyrics', 'DESCRIPTION':'Comment', 'CUSTOM_KEEP':'untouched'})
    if reader == OggOpus:
        audio['R128_TRACK_GAIN'] = '-573'
    else:
        audio['REPLAYGAIN_TRACK_GAIN'] = '-3.0 dB'
    pictures = []
    for kind in [3,4]:
        pic = Picture()
        pic.type, pic.mime, pic.width, pic.height, pic.depth, pic.data = kind, 'image/png', 2, 2, 24, png
        pictures.append(base64.b64encode(pic.write()).decode('ascii'))
    audio['METADATA_BLOCK_PICTURE'] = pictures
    audio.save()
subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=duration=0.25','-metadata','title=Ogg FLAC',
                '-c:a','flac','-fflags','+bitexact','-f','ogg',str(root/'flac.oga')],check=True)

# Monkey's Audio needs the optional mac command-line encoder.
if shutil.which('mac'):
    import tempfile
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / 'source.wav'
        dest = Path(folder) / 'monkey.ape'
        subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=duration=0.25',
                        '-ac','2','-fflags','+bitexact',str(source)],check=True)
        subprocess.run(['mac',str(source),str(dest),'-c2000'],check=True)
        shutil.copyfile(dest, root/'monkey.ape')
    path = root/'monkey.ape'
    tags = APEv2()
    tags.update({'Title':'Original','Artist':['Artist A','Artist B'],'Album':'Album','Track':'2/12',
                 'Disc':'1/2','Year':'2026','Album Artist':'Band','Lyrics':'Lyrics','Comment':'Comment',
                 'REPLAYGAIN_TRACK_GAIN':'-3.0 dB','CUSTOM_KEEP':'untouched'})
    tags['Cover Art (Front)'] = b'front.png\0' + png
    tags['Cover Art (Back)'] = b'back.png\0' + png
    tags['Binary keep'] = b'\x01\x02\x00\x05'
    tags.save(path)
else:
    print("Skipping monkey.ape (mac encoder not installed)")

# A 24-bit WAVE with ID3v2.3 shares the MP3 fixture's metadata.
from mutagen.wave import WAVE
path = root/'pcm.wav'
subprocess.run(['ffmpeg','-v','error','-y','-f','lavfi','-i','sine=duration=0.2','-c:a','pcm_s24le',
                '-fflags','+bitexact',str(path)],check=True)
audio = WAVE(path)
audio.add_tags()
audio.tags.update(ID3(root/'id3v3.mp3'))
audio.save(v2_version=3, v23_sep=None)

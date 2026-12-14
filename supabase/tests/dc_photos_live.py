#!/usr/bin/env python3
"""Live checks for Don't Crack selfies against the real project (Storage, Edge Functions).
Uses the test venue only and deletes its test night afterwards. Needs SUPABASE_SERVICE_KEY and
SUPABASE_ANON_KEY in the environment.

    python3 supabase/tests/dc_photos_live.py
"""
import os, json, time, urllib.request, urllib.error
URL='https://dxdeqsoixtrbxyyhefdg.supabase.co'; SK=os.environ['SUPABASE_SERVICE_KEY']; AK=os.environ['SUPABASE_ANON_KEY']
def req(method, path, body=None, key=SK, headers=None, raw=None):
    h={'apikey':key,'Content-Type':'application/json'}
    if key==SK: h['Authorization']='Bearer '+SK
    h.update(headers or {})
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    r=urllib.request.Request(URL+path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(r) as resp: return resp.status, resp.read()
    except urllib.error.HTTPError as e: return e.code, e.read()
res=[]
def check(n, ok, d=''): res.append(('PASS ' if ok else 'FAIL ')+n+('' if ok else f' ({d})')); print(res[-1])
# 1. function refuses without sign-in / with a bad token / with a wrong code
s,b=req('POST','/functions/v1/dc-photos',{'night':1},key=AK); check('no sign-in is refused (401)', s==401, (s,b))
s,b=req('POST','/functions/v1/dc-photos',{'night':1},key=AK,headers={'Authorization':'Bearer not-a-token'}); check('bad sign-in is refused (401)', s==401, (s,b))
s,b=req('POST','/functions/v1/dc-photos',{'code':'ZZZZZ'},key=AK); check('unknown room code gets no photos (403)', s==403 and b'bad_code' in b, (s,b))
# 2. a test night at the test venue, finished 2 hours ago, with one file
s,b=req('GET','/rest/v1/venues?id=eq.test-2a3936956fbf&select=id,market_id')
v=json.loads(b)[0]
s,b=req('POST','/rest/v1/dc_nights',[{'venue_id':v['id'],'market_id':v['market_id'],'starts_at':'2026-12-14T08:00:00Z','local_date':'2026-12-14',
   'room_code':'TSTPH','status':'finished','finished_at':time.strftime('%Y-%m-%dT%H:%M:%SZ',time.gmtime(time.time()-7200)),'phase':'final'}],headers={'Prefer':'return=representation'})
nid=json.loads(b)[0]['id']; print('night',nid)
jpg=bytes.fromhex('ffd8ffe000104a46494600010100000100010000ffdb004300')+b'\x00'*64+bytes.fromhex('ffd9')
s,b=req('POST',f'/storage/v1/object/dc-photos/{nid}/00000000-0000-0000-0000-000000000000.jpg',raw=jpg,headers={'Content-Type':'image/jpeg'})
check('test file uploaded to the private bucket', s==200, (s,b))
s,b=req('GET',f'/storage/v1/object/public/dc-photos/{nid}/00000000-0000-0000-0000-000000000000.jpg',key=AK)
check('bucket is private: no public link', s>=400, s)
# 3. signed link works, then stops after it expires
s,b=req('POST',f'/storage/v1/object/sign/dc-photos/{nid}/00000000-0000-0000-0000-000000000000.jpg',{'expiresIn':3})
link=URL+'/storage/v1'+json.loads(b)['signedURL']
def get(u):
    try:
        with urllib.request.urlopen(u) as r: return r.status
    except urllib.error.HTTPError as e: return e.code
check('signed link works before it expires', get(link)==200)
time.sleep(6)
st=get(link); check('signed link stops working after it expires', st>=400, st)
# 4. cleanup removes the night's files through the Storage API
s,b=req('POST','/functions/v1/dc-photo-cleanup',{},key=AK); print('cleanup', s, b[:200])
s,b=req('POST','/storage/v1/object/list/dc-photos',{'prefix':str(nid),'limit':10})
check("cleanup deleted the night's files", s==200 and json.loads(b)==[], (s,b))
s,b=req('GET',f'/rest/v1/dc_nights?id=eq.{nid}&select=photos_purged_at')
check('night marked purged', json.loads(b)[0]['photos_purged_at'] is not None, b)
req('DELETE',f'/rest/v1/dc_nights?id=eq.{nid}')
s,b=req('GET',f'/rest/v1/dc_nights?id=eq.{nid}&select=id'); print('test night removed', json.loads(b)==[])

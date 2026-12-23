{* UltraStar Deluxe - Karaoke Game
 *
 * UltraStar Deluxe is the legal property of its developers, whose names
 * are too numerous to list here. Please refer to the COPYRIGHT
 * file distributed with this source distribution.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; see the file COPYING. If not, write to
 * the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor,
 * Boston, MA 02110-1301, USA.
 *}

{**
 * Small HTTP server that lets guests browse the song collection and queue
 * songs from their phone. It only serves one embedded page plus a handful of
 * JSON endpoints, there is no file access of any kind.
 *
 * Everything runs in its own thread and only talks to the game through
 * TWebQueue, which is guarded by a critical section.
 *}
unit UWebServer;

interface

{$IFDEF FPC}
  {$MODE Delphi}
{$ENDIF}

{$I switches.inc}

uses
  SysUtils,
  Classes;

type
  TWebServerThread = class;

  {* One request, so that a phone that stops reading cannot hold up the rest. *}
  TWebClientThread = class(TThread)
    private
      fServer: TWebServerThread;
      fSock:   longint;
    protected
      procedure Execute; override;
    public
      constructor Create(AServer: TWebServerThread; ASock: longint);
  end;

  TWebServerThread = class(TThread)
    private
      fPort:     integer; // port asked for, the bound one may be higher
      fBoundPort: integer;
      fListen:   longint;
      fStartErr: string;
      fStarted:  boolean;

      function  BindAndListen: boolean;
      procedure HandleClient(Sock: longint);
      function  ReadRequest(Sock: longint; out Method, Path, Body: RawByteString): boolean;
      procedure SendRaw(Sock: longint; const Data: RawByteString);
      procedure SendResponse(Sock: longint; const Status, ContentType: RawByteString;
                             const Body: RawByteString; const CacheControl: RawByteString = 'no-store');
      procedure SendCover(Sock: longint; SongID: cardinal);
      procedure SendPhoto(Sock: longint; ID: cardinal);
      procedure Route(Sock: longint; const Method, RequestPath, Body: RawByteString);
    protected
      procedure Execute; override;
    public
      constructor Create(APort: integer);
      property Port: integer read fBoundPort;
      property StartError: string read fStartErr;
      property Started: boolean read fStarted;
  end;

  TWebServer = class
    private
      fThread:   TWebServerThread;
      fPort:     integer;
      fAddress:  string;
      fLastError: string;
    public
      constructor Create;
      destructor  Destroy; override;

      function  Start(APort: integer): boolean;
      procedure Stop;

      function  Running: boolean;
      property  Port: integer read fPort;
      { address guests have to open, e.g. http://192.168.1.20:8080 }
      property  Address: string read fAddress;
      { why the server is not running, empty if it is }
      property  LastError: string read fLastError;
  end;

var
  WebServer: TWebServer;

{* Address of the running server, empty string if it is not running. *}
function WebServerAddress: string;

{* Reason why the server is not running, empty string while it is. *}
function WebServerError: string;

implementation

uses
  Sockets,
  {$IFNDEF MSWINDOWS}
  BaseUnix,
  UnixType,
  {$ENDIF}
  Math,
  StrUtils,
  sdl2,
  UIni,
  UImage,
  ULog,
  UPath,
  UPathUtils,
  USongs,
  UWebQueue;

const
  // a request that is not complete after this many bytes is dropped
  MaxRequestSize = 16 * 1024;
  // a scaled down photo arrives base64 encoded in the body
  MaxBodySize    = 256 * 1024;
  // clients that stop talking to us must not block the whole server
  ClientTimeoutMs = 3000;
  // if the configured port is taken, try a few of the following ones
  PortsToTry = 12;
  // requests handled at the same time; a party does not need more
  MaxClients = 16;
  // long edge of the cover thumbnails served to the phones
  CoverThumbSize = 256;
  // file types looked for next to a song txt
  AudioKinds = '.mp3 .ogg .m4a .opus .wav .flac .aac .wma ';
  VideoKinds = '.mp4 .webm .mkv .avi .mov .m4v .mpg .mpeg .ogv .wmv .flv .divx ';

{$IFDEF DARWIN}
const
  // <sys/socket.h>, not exported by every FPC version
  USDX_SO_NOSIGPIPE = $1022;
{$ENDIF}

{$IF Defined(UNIX) and not Defined(DARWIN)}
const
  // <sys/socket.h>, keeps send() from raising SIGPIPE
  USDX_MSG_NOSIGNAL = $4000;
{$IFEND}

{$IFDEF MSWINDOWS}
const
  // winsock2.h
  USDX_SO_RCVTIMEO = $1006;
  USDX_SO_SNDTIMEO = $1005;
{$ENDIF}

var
  CachedPage: RawByteString = '';
  CachedPlayersPage: RawByteString = '';
  CachedBrokenPage: RawByteString = '';
  CachedVideoPage: RawByteString = '';
  CachedWishesPage:  RawByteString = '';
  ActiveClients: longint = 0;
  ThumbLock: TRTLCriticalSection;

{$I UWebMenu.inc}
{$I UWebQueuePage.inc}
{$I UWebPlayersPage.inc}
{$I UWebBrokenPage.inc}
{$I UWebVideoPage.inc}
{$I UWebWishesPage.inc}

{ small helpers }

function JsonEscape(const S: UTF8String): RawByteString;
var
  I: integer;
  C: char;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    case C of
      '"':  Result := Result + '\"';
      '\':  Result := Result + '\\';
      #8:   Result := Result + '\b';
      #9:   Result := Result + '\t';
      #10:  Result := Result + '\n';
      #12:  Result := Result + '\f';
      #13:  Result := Result + '\r';
      else
        if (C < #32) then
          Result := Result + '\u00' + LowerCase(IntToHex(Ord(C), 2))
        else
          Result := Result + C;
    end;
  end;
end;

function UrlDecode(const S: RawByteString): RawByteString;
var
  I, Len: integer;
  Code: integer;
begin
  Result := '';
  I := 1;
  Len := Length(S);
  while (I <= Len) do
  begin
    if (S[I] = '+') then
      Result := Result + ' '
    else if (S[I] = '%') and (I + 2 <= Len) and
            TryStrToInt('$' + Copy(S, I + 1, 2), Code) then
    begin
      Result := Result + Chr(Code);
      Inc(I, 2);
    end
    else
      Result := Result + S[I];
    Inc(I);
  end;
end;

{**
 * Reads a single parameter out of a query string or an urlencoded body.
 *}
function GetParam(const Query, Name: RawByteString): RawByteString;
var
  Params: TStringList;
  I, P: integer;
  Key: RawByteString;
begin
  Result := '';

  Params := TStringList.Create;
  try
    Params.Delimiter := '&';
    Params.StrictDelimiter := true;
    Params.DelimitedText := Query;

    for I := 0 to Params.Count - 1 do
    begin
      P := Pos('=', Params[I]);
      if (P <= 0) then
        Continue;

      Key := Copy(Params[I], 1, P - 1);
      if (UrlDecode(Key) = Name) then
      begin
        Result := UrlDecode(Copy(Params[I], P + 1, Length(Params[I]) - P));
        Exit;
      end;
    end;
  finally
    Params.Free;
  end;
end;

function ParamToInt(const Query, Name: RawByteString; Default: integer): integer;
begin
  Result := StrToIntDef(GetParam(Query, Name), Default);
end;

{* Ids sent by a client can be anything, 0 stands for "no match". *}
function ParamToID(const Query, Name: RawByteString): cardinal;
var
  Value: int64;
begin
  Value := StrToInt64Def(GetParam(Query, Name), 0);
  if (Value < 0) or (Value > High(cardinal)) then
    Value := 0;

  Result := cardinal(Value);
end;

function WebServerAddress: string;
begin
  if Assigned(WebServer) and WebServer.Running then
    Result := WebServer.Address
  else
    Result := '';
end;

function WebServerError: string;
begin
  if (not Assigned(WebServer)) then
    Result := 'not started'
  else
    Result := WebServer.LastError;
end;

{**
 * IP address this machine is reachable at in the local network. Asking a
 * connectionless UDP socket which interface it would use avoids having to
 * enumerate interfaces, no packet is sent.
 *}
function DetectLocalAddress: string;
var
  Sock: longint;
  Addr, Local: TInetSockAddr;
  Len: longint;
begin
  Result := '127.0.0.1';

  Sock := fpSocket(AF_INET, SOCK_DGRAM, 0);
  if (Sock < 0) then
    Exit;

  try
    FillChar(Addr, SizeOf(Addr), 0);
    Addr.sin_family := AF_INET;
    Addr.sin_port := htons(53);
    Addr.sin_addr := StrToNetAddr('8.8.8.8');

    if (fpConnect(Sock, @Addr, SizeOf(Addr)) <> 0) then
      Exit;

    Len := SizeOf(Local);
    FillChar(Local, SizeOf(Local), 0);
    if (fpGetSockName(Sock, @Local, @Len) <> 0) then
      Exit;

    if (Local.sin_addr.s_addr <> 0) then
      Result := NetAddrToStr(Local.sin_addr);
  finally
    CloseSocket(Sock);
  end;
end;

{**
 * Builds the address the guests have to open. [WebQueue] Address in the config
 * overrides the detected one, which is what machines with several host names
 * or network interfaces need. It takes a host name, a host:port or a complete
 * URL.
 *}
function BuildDisplayAddress(Port: integer): string;
var
  Custom: string;
begin
  Custom := Trim(Ini.WebQueueAddress);

  if (Custom = '') then
  begin
    Result := Format('http://%s:%d', [DetectLocalAddress, Port]);
    Exit;
  end;

  // a complete URL is taken as it is
  if (Pos('://', Custom) > 0) then
  begin
    Result := Custom;
    Exit;
  end;

  // host without a port gets the port the server actually listens on
  if (Pos(':', Custom) > 0) then
    Result := 'http://' + Custom
  else
    Result := Format('http://%s:%d', [Custom, Port]);
end;

{ TWebServerThread }

constructor TWebServerThread.Create(APort: integer);
begin
  fPort      := APort;
  fBoundPort := APort;
  fListen    := -1;
  fStartErr  := '';
  fStarted   := false;

  inherited Create(false);
end;

{**
 * Binds the configured port. Other programs on the machine may hold it, so a
 * few of the following ports are tried as well instead of leaving the feature
 * silently switched off. The port that worked is reported back through
 * fBoundPort and ends up in the address shown in-game.
 *}
function TWebServerThread.BindAndListen: boolean;
var
  Addr: TInetSockAddr;
  One:  longint;
  Port: integer;
begin
  Result := false;

  for Port := fPort to fPort + PortsToTry - 1 do
  begin
    if (Port > 65535) then
      Break;

    fListen := fpSocket(AF_INET, SOCK_STREAM, 0);
    if (fListen < 0) then
    begin
      fStartErr := 'could not create socket';
      Exit;
    end;

    One := 1;
    fpSetSockOpt(fListen, SOL_SOCKET, SO_REUSEADDR, @One, SizeOf(One));

    FillChar(Addr, SizeOf(Addr), 0);
    Addr.sin_family      := AF_INET;
    Addr.sin_port        := htons(word(Port));
    Addr.sin_addr.s_addr := 0; // INADDR_ANY, guests connect over the network

    if (fpBind(fListen, @Addr, SizeOf(Addr)) = 0) and
       (fpListen(fListen, 16) = 0) then
    begin
      fBoundPort := Port;
      if (Port <> fPort) then
        Log.LogWarn(Format('Port %d is in use, listening on %d instead', [fPort, Port]),
                    'UWebServer');
      fStartErr := '';
      Result := true;
      Exit;
    end;

    CloseSocket(fListen);
    fListen := -1;
  end;

  fStartErr := Format('ports %d to %d are all in use', [fPort, fPort + PortsToTry - 1]);
end;

procedure TWebServerThread.Execute;
var
  Client: longint;
{$IFDEF MSWINDOWS}
  TimeoutMs: longint;
{$ELSE}
  TV: TTimeVal;
  {$IFDEF DARWIN}
  One: longint;
  {$ENDIF}
{$ENDIF}
begin
  if not BindAndListen then
  begin
    fStarted := true; // unblocks Start(), StartError tells what went wrong
    Exit;
  end;

  fStarted := true;

  while not Terminated do
  begin
    Client := fpAccept(fListen, nil, nil);

    if Terminated then
    begin
      if (Client >= 0) then
        CloseSocket(Client);
      Break;
    end;

    if (Client < 0) then
    begin
      // transient error, do not spin at full speed
      Sleep(50);
      Continue;
    end;

    {$IFDEF MSWINDOWS}
      TimeoutMs := ClientTimeoutMs;
      fpSetSockOpt(Client, SOL_SOCKET, USDX_SO_RCVTIMEO, @TimeoutMs, SizeOf(TimeoutMs));
      fpSetSockOpt(Client, SOL_SOCKET, USDX_SO_SNDTIMEO, @TimeoutMs, SizeOf(TimeoutMs));
    {$ELSE}
      TV.tv_sec  := ClientTimeoutMs div 1000;
      TV.tv_usec := 0;
      fpSetSockOpt(Client, SOL_SOCKET, SO_RCVTIMEO, @TV, SizeOf(TV));
      fpSetSockOpt(Client, SOL_SOCKET, SO_SNDTIMEO, @TV, SizeOf(TV));
      {$IFDEF DARWIN}
        One := 1;
        // writing to a socket the phone already closed must not kill the game
        fpSetSockOpt(Client, SOL_SOCKET, USDX_SO_NOSIGPIPE, @One, SizeOf(One));
      {$ENDIF}
    {$ENDIF}

    if (InterlockedIncrement(ActiveClients) > MaxClients) then
    begin
      // rather drop one request than let the queue of phones build up
      InterlockedDecrement(ActiveClients);
      CloseSocket(Client);
      Continue;
    end;

    TWebClientThread.Create(Self, Client);
  end;

  if (fListen >= 0) then
  begin
    CloseSocket(fListen);
    fListen := -1;
  end;
end;

{ TWebClientThread }

constructor TWebClientThread.Create(AServer: TWebServerThread; ASock: longint);
begin
  fServer         := AServer;
  fSock           := ASock;
  FreeOnTerminate := true;

  inherited Create(false);
end;

procedure TWebClientThread.Execute;
begin
  try
    try
      fServer.HandleClient(fSock);
    except
      on E: Exception do
        Log.LogError('Request failed: ' + E.Message, 'UWebServer');
    end;
  finally
    CloseSocket(fSock);
    InterlockedDecrement(ActiveClients);
  end;
end;

procedure TWebServerThread.SendRaw(Sock: longint; const Data: RawByteString);
var
  Sent, Res, Total: longint;
  Flags: longint;
begin
  Total := Length(Data);
  Sent  := 0;

  Flags := 0;
  {$IF Defined(UNIX) and not Defined(DARWIN)}
    Flags := USDX_MSG_NOSIGNAL;
  {$IFEND}

  while (Sent < Total) do
  begin
    Res := fpSend(Sock, @Data[Sent + 1], Total - Sent, Flags);
    if (Res <= 0) then
      Exit; // client is gone, nothing we can do about it
    Inc(Sent, Res);
  end;
end;

procedure TWebServerThread.SendResponse(Sock: longint; const Status, ContentType: RawByteString;
                                        const Body: RawByteString; const CacheControl: RawByteString = 'no-store');
var
  Header: RawByteString;
begin
  Header := 'HTTP/1.1 ' + Status + #13#10 +
            'Content-Type: ' + ContentType + #13#10 +
            'Content-Length: ' + IntToStr(Length(Body)) + #13#10 +
            'Cache-Control: ' + CacheControl + #13#10 +
            'Connection: close' + #13#10#13#10;

  SendRaw(Sock, Header + Body);
end;

function TWebServerThread.ReadRequest(Sock: longint; out Method, Path, Body: RawByteString): boolean;
var
  Buffer:  RawByteString;
  Chunk:   array[0..2047] of AnsiChar;
  Res:     longint;
  HeadEnd: integer;
  Line:    RawByteString;
  Headers: RawByteString;
  P, ContentLength: integer;
  LenPos:  integer;
begin
  Result  := false;
  Method  := '';
  Path    := '';
  Body    := '';
  Buffer  := '';
  HeadEnd := 0;

  // read until the header is complete
  while (HeadEnd = 0) do
  begin
    Res := fpRecv(Sock, @Chunk[0], SizeOf(Chunk), 0);
    if (Res <= 0) then
      Exit;

    SetLength(Buffer, Length(Buffer) + Res);
    System.Move(Chunk[0], Buffer[Length(Buffer) - Res + 1], Res);

    HeadEnd := Pos(#13#10#13#10, Buffer);
    if (HeadEnd = 0) and (Length(Buffer) > MaxRequestSize) then
      Exit;
  end;

  Headers := Copy(Buffer, 1, HeadEnd - 1);
  Body    := Copy(Buffer, HeadEnd + 4, Length(Buffer) - HeadEnd - 3);

  // request line
  P := Pos(#13#10, Headers);
  if (P > 0) then
    Line := Copy(Headers, 1, P - 1)
  else
    Line := Headers;

  P := Pos(' ', Line);
  if (P <= 0) then
    Exit;

  Method := UpperCase(Copy(Line, 1, P - 1));
  Line   := Copy(Line, P + 1, Length(Line) - P);

  P := Pos(' ', Line);
  if (P > 0) then
    Path := Copy(Line, 1, P - 1)
  else
    Path := Line;

  // body, if the client announced one
  ContentLength := 0;
  LenPos := Pos('content-length:', LowerCase(Headers));
  if (LenPos > 0) then
  begin
    Line := Copy(Headers, LenPos + 15, 20);
    P := Pos(#13#10, Line);
    if (P > 0) then
      Line := Copy(Line, 1, P - 1);
    ContentLength := StrToIntDef(Trim(Line), 0);
  end;

  if (ContentLength > MaxBodySize) then
    Exit;

  while (Length(Body) < ContentLength) do
  begin
    Res := fpRecv(Sock, @Chunk[0], SizeOf(Chunk), 0);
    if (Res <= 0) then
      Break;

    SetLength(Body, Length(Body) + Res);
    System.Move(Chunk[0], Body[Length(Body) - Res + 1], Res);
  end;

  Result := (Method <> '') and (Path <> '');
end;

procedure TWebServerThread.HandleClient(Sock: longint);
var
  Method, Path, Body: RawByteString;
begin
  if not ReadRequest(Sock, Method, Path, Body) then
    Exit;

  Route(Sock, Method, Path, Body);
end;

function SongsToJson(const Songs: TWebSongArray; Total, Offset: integer): RawByteString;
var
  I: integer;
begin
  Result := '{"total":' + IntToStr(Total) + ',"offset":' + IntToStr(Offset) + ',"songs":[';

  for I := 0 to High(Songs) do
  begin
    if (I > 0) then
      Result := Result + ',';

    Result := Result +
      '{"id":' + IntToStr(Songs[I].ID) +
      ',"artist":"' + JsonEscape(Songs[I].Artist) +
      '","title":"' + JsonEscape(Songs[I].Title) +
      '","language":"' + JsonEscape(Songs[I].Language) +
      '","genre":"' + JsonEscape(Songs[I].Genre) +
      '","year":' + IntToStr(Songs[I].Year) +
      ',"played":' + IntToStr(Songs[I].Played) +
      ',"today":' + IfThen(Songs[I].PlayedToday, 'true', 'false') +
      ',"secs":' + IntToStr(Songs[I].Duration) +
      ',"duet":' + IfThen(Songs[I].IsDuet, 'true', 'false') +
      ',"short":' + IfThen(Songs[I].HasMedley, 'true', 'false') + '}';
  end;

  Result := Result + ']}';
end;

function PlayersToJson: RawByteString;
var
  Players: TWebPlayerArray;
  Singing: boolean;
  I: integer;
begin
  Players := WebQueue.GetPlayers(Singing);

  Result := '{"singing":' + IfThen(Singing, 'true', 'false') + ',"players":[';

  for I := 0 to High(Players) do
  begin
    if (I > 0) then
      Result := Result + ',';

    Result := Result +
      '{"name":"' + JsonEscape(Players[I].Name) +
      '","color":"' + JsonEscape(Players[I].Color) +
      '","rgb":"' + Players[I].RGB +
      '","score":' + IntToStr(Players[I].Score) +
      ',"photo":' + IntToStr(Players[I].Photo) + '}';
  end;

  Result := Result + ']}';
end;

function RosterToJson: RawByteString;
var
  Roster: TWebRosterArray;
  I: integer;
begin
  Roster := WebQueue.GetRoster;

  Result := '{"players":[';
  for I := 0 to High(Roster) do
  begin
    if (I > 0) then
      Result := Result + ',';

    Result := Result +
      '{"id":' + IntToStr(Roster[I].ID) +
      ',"name":"' + JsonEscape(Roster[I].Name) +
      '","photo":' + IfThen(Roster[I].HasPhoto, 'true', 'false') + '}';
  end;
  Result := Result + ']}';
end;

function QueueToJson: RawByteString;
var
  Entries: TWebQueueEntryArray;
  I: integer;
begin
  Entries := WebQueue.GetEntries;

  Result := '{"rev":' + IntToStr(WebQueue.Revision) + ',"entries":[';

  for I := 0 to High(Entries) do
  begin
    if (I > 0) then
      Result := Result + ',';

    Result := Result +
      '{"entry":' + IntToStr(Entries[I].EntryID) +
      ',"id":' + IntToStr(Entries[I].SongID) +
      ',"artist":"' + JsonEscape(Entries[I].Artist) +
      '","title":"' + JsonEscape(Entries[I].Title) +
      '","singer":"' + JsonEscape(Entries[I].Singer) +
      '","short":' + IfThen(Entries[I].Short, 'true', 'false') + '}';
  end;

  Result := Result + ']}';
end;

{**
 * Scales a cover down once and keeps it in the user folder. The originals are
 * often several hundred KB, which a phone showing a grid of them cannot afford.
 *
 * shortcut: runs on a request thread rather than the main thread. SDL_image
 * decoding is CPU side, so this is fine; move it to the per frame main thread
 * hook in UWebQueue if it ever turns out not to be.
 *}
function MakeCoverThumbnail(const Source, Target: IPath): boolean;
var
  Surface, Converted: PSDL_Surface;
  W, H:    integer;
  Scale:   real;
begin
  Result := false;

  EnterCriticalSection(ThumbLock);
  try
    // another request may have generated it while we waited
    if Target.IsFile then
    begin
      Result := true;
      Exit;
    end;

    Surface := LoadImage(Source);
    if (Surface = nil) then
      Exit;

    try
      // ScaleImage silently does nothing for any other format, and the JPEG
      // writer wants 24 bit as well
      if (Surface^.format^.format <> SDL_PIXELFORMAT_RGB24) then
      begin
        Converted := SDL_ConvertSurfaceFormat(Surface, SDL_PIXELFORMAT_RGB24, 0);
        if (Converted = nil) then
          Exit;
        SDL_FreeSurface(Surface);
        Surface := Converted;
      end;

      W := Surface^.w;
      H := Surface^.h;
      if (W <= 0) or (H <= 0) then
        Exit;

      // keep the aspect ratio, covers are not all square
      Scale := CoverThumbSize / Max(W, H);
      if (Scale < 1) then
      begin
        W := Max(1, Round(W * Scale));
        H := Max(1, Round(H * Scale));
        ScaleImage(Surface, W, H);
      end;

      Result := WriteJPGImage(Target, Surface, 80, false);
    finally
      SDL_FreeSurface(Surface);
    end;
  finally
    LeaveCriticalSection(ThumbLock);
  end;
end;

function ReadFileBytes(const FileName: IPath; out Data: RawByteString): boolean;
var
  Stream: TUnicodeMemoryStream;
begin
  Result := false;
  Data   := '';

  Stream := TUnicodeMemoryStream.Create;
  try
    try
      Stream.LoadFromFile(FileName);
    except
      Exit;
    end;

    SetLength(Data, Stream.Size);
    if (Stream.Size > 0) then
      System.Move(Stream.Memory^, Data[1], Stream.Size);

    Result := true;
  finally
    Stream.Free;
  end;
end;

procedure TWebServerThread.SendCover(Sock: longint; SongID: cardinal);
var
  CoverPath: UTF8String;
  CacheFile: IPath;
  Data:      RawByteString;
begin
  CoverPath := WebQueue.CoverOf(SongID);

  if (CoverPath = '') or WebCoversPath.IsUnset then
  begin
    SendResponse(Sock, '404 Not Found', 'text/plain; charset=utf-8', 'no cover');
    Exit;
  end;

  CacheFile := WebCoversPath.Append(IntToStr(SongID) + '.jpg');

  if (not CacheFile.IsFile) and (not MakeCoverThumbnail(Path(CoverPath), CacheFile)) then
  begin
    SendResponse(Sock, '404 Not Found', 'text/plain; charset=utf-8', 'cover unreadable');
    Exit;
  end;

  if not ReadFileBytes(CacheFile, Data) then
  begin
    SendResponse(Sock, '404 Not Found', 'text/plain; charset=utf-8', 'cover unreadable');
    Exit;
  end;

  // the thumbnail for a song id never changes, let the phone keep it
  SendResponse(Sock, '200 OK', 'image/jpeg', Data, 'public, max-age=86400');
end;

function UrlEncode(const Text: RawByteString): RawByteString;
var
  I: integer;
begin
  Result := '';
  for I := 1 to Length(Text) do
    if (Text[I] in ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~']) then
      Result := Result + Text[I]
    else
      Result := Result + '%' + IntToHex(Ord(Text[I]), 2);
end;

{* Minimal HTTP client, enough to talk to the USDB Syncer on this machine.
   Only a numeric host or localhost, no redirects, no chunked bodies - the
   syncer is a Flask app answering with plain Content-Length responses. *}
function HttpAsk(const Method, Path, Body: RawByteString; out Answer: RawByteString): boolean;
var
  Host:    RawByteString;
  Port, P: integer;
  Addr:    TInetSockAddr;
  Sock:    longint;
  Request: RawByteString;
  Chunk:   array[0..4095] of byte;
  Res:     integer;
  Target:  RawByteString;
{$IFDEF MSWINDOWS}
  TimeoutMs: longint;
{$ELSE}
  Timeout: TTimeVal;
{$ENDIF}
begin
  Result := false;
  Answer := '';

  Target := Ini.WebQueueSyncer;
  if (Target = '') then
    Exit;

  // http://host:port
  P := Pos('://', Target);
  if (P > 0) then
    Target := Copy(Target, P + 3, Length(Target));
  while (Length(Target) > 0) and (Target[Length(Target)] = '/') do
    SetLength(Target, Length(Target) - 1);

  Port := 80;
  P := Pos(':', Target);
  if (P > 0) then
  begin
    Port := StrToIntDef(Copy(Target, P + 1, Length(Target)), 80);
    Host := Copy(Target, 1, P - 1);
  end
  else
    Host := Target;

  if (LowerCase(Host) = 'localhost') then
    Host := '127.0.0.1';

  Sock := fpSocket(AF_INET, SOCK_STREAM, 0);
  if (Sock < 0) then
    Exit;

  try
    {$IFDEF MSWINDOWS}
      TimeoutMs := 5000;
      fpSetSockOpt(Sock, SOL_SOCKET, USDX_SO_RCVTIMEO, @TimeoutMs, SizeOf(TimeoutMs));
      fpSetSockOpt(Sock, SOL_SOCKET, USDX_SO_SNDTIMEO, @TimeoutMs, SizeOf(TimeoutMs));
    {$ELSE}
      Timeout.tv_sec  := 5;
      Timeout.tv_usec := 0;
      fpSetSockOpt(Sock, SOL_SOCKET, SO_RCVTIMEO, @Timeout, SizeOf(Timeout));
      fpSetSockOpt(Sock, SOL_SOCKET, SO_SNDTIMEO, @Timeout, SizeOf(Timeout));
    {$ENDIF}

    FillChar(Addr, SizeOf(Addr), 0);
    Addr.sin_family := AF_INET;
    Addr.sin_port   := htons(Port);
    Addr.sin_addr   := StrToNetAddr(Host);
    if (Addr.sin_addr.s_addr = 0) then
      Exit;

    if (fpConnect(Sock, @Addr, SizeOf(Addr)) <> 0) then
      Exit;

    Request := Method + ' ' + Path + ' HTTP/1.1'#13#10 +
               'Host: ' + Host + #13#10 +
               'Connection: close'#13#10;
    if (Method = 'POST') then
      Request := Request +
                 'Content-Type: application/x-www-form-urlencoded'#13#10 +
                 'Content-Length: ' + IntToStr(Length(Body)) + #13#10;
    Request := Request + #13#10 + Body;

    P := 0;
    {$IF Defined(UNIX) and not Defined(DARWIN)}
      P := USDX_MSG_NOSIGNAL;
    {$IFEND}
    if (fpSend(Sock, @Request[1], Length(Request), P) <= 0) then
      Exit;

    repeat
      Res := fpRecv(Sock, @Chunk[0], SizeOf(Chunk), 0);
      if (Res > 0) then
      begin
        SetLength(Answer, Length(Answer) + Res);
        System.Move(Chunk[0], Answer[Length(Answer) - Res + 1], Res);
      end;
    until (Res <= 0) or (Length(Answer) > 512 * 1024);

    // cut the headers off
    P := Pos(#13#10#13#10, Answer);
    if (P = 0) then
      Exit;

    Result := Pos('200', Copy(Answer, 1, 15)) > 0;
    Answer := Copy(Answer, P + 4, Length(Answer));
  finally
    CloseSocket(Sock);
  end;
end;

{* The Syncer serves its own UI with htmx, so a song list arrives as table
   rows rather than JSON - its /api/songs answers with an error. A row carries
   everything the page needs: the id in the like button, artist, title and year
   in the three plain cells, and a download button only while the song is
   missing from the collection. *}
function SyncerRows(const Search: RawByteString; WantID: integer;
                    out Json: RawByteString): boolean;
const
  Cell  = '<td class="px-1 md:px-4">';
  Like  = 'hx-put="/fragments/songs/';
  Offer = 'title="Request download"';
var
  Page, Row, Fields: RawByteString;
  Start, Stop, At, I, ID: integer;
  Count: integer;

  // the cells hold plain text, but an ampersand or a quote arrives encoded
  function Plain(const S: RawByteString): RawByteString;
  begin
    Result := StringReplace(S, '&#39;', '''', [rfReplaceAll]);
    Result := StringReplace(Result, '&quot;', '"', [rfReplaceAll]);
    Result := StringReplace(Result, '&lt;', '<', [rfReplaceAll]);
    Result := StringReplace(Result, '&gt;', '>', [rfReplaceAll]);
    Result := StringReplace(Result, '&#34;', '"', [rfReplaceAll]);
    Result := Trim(StringReplace(Result, '&amp;', '&', [rfReplaceAll]));
  end;

  function NextCell(var From: integer): RawByteString;
  var
    A, B: integer;
  begin
    Result := '';
    A := PosEx(Cell, Row, From);
    if (A = 0) then
      Exit;
    A := A + Length(Cell);
    B := PosEx('</td>', Row, A);
    if (B = 0) then
      Exit;
    From := B;
    Result := Plain(Copy(Row, A, B - A));
  end;

begin
  Result := false;
  Json := '';

  if not HttpAsk('GET', '/fragments/songs?offset=0&limit=25&sort_by=artist' +
                        '&sort_order=asc&search=' + UrlEncode(Search), '', Page) then
    Exit;

  Result := true;
  Count := 0;
  Start := Pos('<tr', Page);

  while (Start > 0) and (Count < 25) do
  begin
    Stop := PosEx('<tr', Page, Start + 3);
    if (Stop = 0) then
      Row := Copy(Page, Start, Length(Page))
    else
      Row := Copy(Page, Start, Stop - Start);
    Start := Stop;

    At := Pos(Like, Row);
    if (At = 0) then
      Continue;
    // the id is zero padded and followed by /like
    I := At + Length(Like);
    ID := 0;
    while (I <= Length(Row)) and (Row[I] in ['0'..'9']) do
    begin
      ID := ID * 10 + (Ord(Row[I]) - Ord('0'));
      Inc(I);
    end;
    if (ID = 0) then
      Continue;

    if (WantID > 0) then
    begin
      if (ID <> WantID) then
        Continue;
      // no download button left means the Syncer has it on disk
      if (Pos(Offer, Row) > 0) then
        Json := '{"status":"Downloading"}'
      else
        Json := '{"status":"Synchronized"}';
      Exit;
    end;

    { A row without a download button is one the Syncer believes it already
      has. It is still worth listing: the song is plainly not in the
      collection, and saying nothing at all looks like a broken search. }
    I := 1;
    Fields := '{"song_id":' + IntToStr(ID) +
              ',"artist":"' + JsonEscape(NextCell(I)) + '"' +
              ',"title":"'  + JsonEscape(NextCell(I)) + '"' +
              ',"year":"'   + JsonEscape(NextCell(I)) + '"' +
              IfThen(Pos(Offer, Row) = 0, ',"have":true', '') + '}';
    if (Count > 0) then
      Json := Json + ',';
    Json := Json + Fields;
    Inc(Count);
  end;

  if (WantID > 0) and (Json = '') then
    Json := '{"status":"None"}';
end;

{* A file of the given kind lying next to a song file. Used to tell a folder
   that only misses a tag from one that really has nothing. The extensions
   are a blank separated list, each with its dot. *}
function FindFileIn(const TxtPath, Kinds: UTF8String): UTF8String;
var
  Search: TSearchRec;
  Ext:    UTF8String;
begin
  Result := '';
  if (FindFirst(ExtractFilePath(TxtPath) + '*', faAnyFile, Search) = 0) then
  begin
    repeat
      // a name without extension would match the blank between the entries
      Ext := LowerCase(ExtractFileExt(Search.Name));
      if ((Search.Attr and faDirectory) = 0) and (Ext <> '') and
         (Pos(Ext + ' ', Kinds) > 0) then
        Result := Search.Name;
    until (Result <> '') or (FindNext(Search) <> 0);
    FindClose(Search);
  end;
end;

{* The game reads a song file once at startup, so a tag written since then
   is only in the file. Asking the file keeps the list from offering the same
   song again after it was fixed. *}
function TxtHasVideoTag(const TxtPath: UTF8String): boolean;
var
  Stream: TBinaryFileStream;
  Head:   RawByteString;
begin
  Result := false;
  try
    Stream := TBinaryFileStream.Create(Path(TxtPath), fmOpenRead);
    try
      SetLength(Head, Min(8192, Stream.Size));
      if (Length(Head) > 0) then
        Stream.Read(Head[1], Length(Head));
    finally
      Stream.Free;
    end;
  except
    Exit;
  end;

  Result := Pos('#VIDEO', UpperCase(Head)) > 0;
end;

{* For the /videos page: the songs with a video in the folder that the txt
   does not mention, and the ones that have no video anywhere. One walk over
   the collection answers both. *}
function VideolessJson: RawByteString;
var
  Songs:      TWebSongArray;
  Video:      UTF8String;
  Unused, No: RawByteString;
  I:          integer;
begin
  WebQueue.CopySongs(Songs);

  Unused := '';
  No     := '';
  for I := 0 to High(Songs) do
  begin
    Video := FindFileIn(Songs[I].Path, VideoKinds);

    if (Video = '') then
    begin
      if (No <> '') then
        No := No + ',';
      No := No + '{"artist":"' + JsonEscape(Songs[I].Artist) +
            '","title":"' + JsonEscape(Songs[I].Title) + '"}';
      Continue;
    end;

    // a tag written since the game read the song is only in the file
    if Songs[I].HasVideo or TxtHasVideoTag(Songs[I].Path) then
      Continue;

    if (Unused <> '') then
      Unused := Unused + ',';
    Unused := Unused + '{"path":"' + JsonEscape(Songs[I].Path) +
              '","artist":"' + JsonEscape(Songs[I].Artist) +
              '","title":"' + JsonEscape(Songs[I].Title) +
              '","video":"' + JsonEscape(Video) + '"}';
  end;

  Result := '{"songs":[' + Unused + '],"none":[' + No + ']}';
end;

{* The song files the game refused, for the /broken page. *}
function BrokenJson: RawByteString;
var
  Songs: TBrokenSongArray;
  I:     integer;
begin
  WebQueue.CopyBroken(Songs);

  Result := '';
  for I := 0 to High(Songs) do
  begin
    if (I > 0) then
      Result := Result + ',';
    Result := Result + '{"path":"' + JsonEscape(Songs[I].Path) +
              '","problem":"' + JsonEscape(Songs[I].Problem) +
              '","audio":"' + JsonEscape(FindFileIn(Songs[I].Path, AudioKinds)) + '"' +
              IfThen(LooseSongFile(Songs[I].Path), ',"loose":true', '') + '}';
  end;
  Result := '{"songs":[' + Result + ']}';
end;

procedure TWebServerThread.SendPhoto(Sock: longint; ID: cardinal);
var
  Photo: UTF8String;
  Data:  RawByteString;
begin
  Photo := WebQueue.RosterPhoto(ID);

  if (Photo = '') or (not ReadFileBytes(Path(Photo), Data)) then
  begin
    SendResponse(Sock, '404 Not Found', 'text/plain; charset=utf-8', 'no photo');
    Exit;
  end;

  SendResponse(Sock, '200 OK', 'image/jpeg', Data);
end;

procedure TWebServerThread.Route(Sock: longint; const Method, RequestPath, Body: RawByteString);
var
  Target, Query: RawByteString;
  P: integer;
  Songs: TWebSongArray;
  Total, Offset, Limit, Added: integer;
  Answer: RawByteString;
  Problem: UTF8String;
  FreshIds: TSongIDArray;
  Fresh: integer;
begin
  Target := RequestPath;
  Query  := '';

  P := Pos('?', Target);
  if (P > 0) then
  begin
    Query  := Copy(Target, P + 1, Length(Target) - P);
    Target := Copy(Target, 1, P - 1);
  end;

  if (Method <> 'GET') and (Method <> 'POST') then
  begin
    SendResponse(Sock, '405 Method Not Allowed', 'text/plain; charset=utf-8', 'method not allowed');
    Exit;
  end;

  // the song request page
  if (Method = 'GET') and ((Target = '/') or (Target = '/index.html')) then
  begin
    SendResponse(Sock, '200 OK', 'text/html; charset=utf-8', CachedPage);
    Exit;
  end;

  if (Method = 'GET') and ((Target = '/players') or (Target = '/players.html')) then
  begin
    SendResponse(Sock, '200 OK', 'text/html; charset=utf-8', CachedPlayersPage);
    Exit;
  end;

  if (Method = 'GET') and ((Target = '/wuensche') or (Target = '/wishes')) then
  begin
    SendResponse(Sock, '200 OK', 'text/html; charset=utf-8', CachedWishesPage);
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/wishes') then
  begin
    SendResponse(Sock, '200 OK', 'text/plain; charset=utf-8', WebQueue.GetWishes);
    Exit;
  end;

  // the song folders the game refused, and throwing one away
  if (Method = 'GET') and (Target = '/broken') then
  begin
    SendResponse(Sock, '200 OK', 'text/html; charset=utf-8', CachedBrokenPage);
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/broken') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', BrokenJson);
    Exit;
  end;

  if (Method = 'GET') and (Target = '/videos') then
  begin
    SendResponse(Sock, '200 OK', 'text/html; charset=utf-8', CachedVideoPage);
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/videoless') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', VideolessJson);
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/videoless/fix') then
  begin
    if WebQueue.AddVideoTag(GetParam(Body, 'path'), GetParam(Body, 'video'), Problem) then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"ok":true}')
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"error":"' + JsonEscape(Problem) + '"}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/broken/delete') then
  begin
    if WebQueue.RemoveBroken(GetParam(Body, 'path'), Problem) then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"ok":true}')
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"error":"' + JsonEscape(Problem) + '"}');
    Exit;
  end;

  // the USDB Syncer, if one is configured, searched and started from here so
  // the phones never have to reach it themselves
  if (Method = 'GET') and (Target = '/api/usdb') then
  begin
    if (Ini.WebQueueSyncer = '') then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"off":true}')
    else if SyncerRows(GetParam(Query, 'q'), 0, Answer) then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"songs":[' + Answer + ']}')
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"error":"The USDB Syncer did not answer"}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/usdb/download') then
  begin
    if HttpAsk('POST', '/fragments/songs/' + IntToStr(ParamToID(Body, 'id')) +
                       '/download', '', Answer) then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"status":"Downloading"}')
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"error":"The download could not be started"}');
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/usdb/status') then
  begin
    if SyncerRows(GetParam(Query, 'q'), ParamToID(Query, 'id'), Answer) then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', Answer)
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"error":"The USDB Syncer did not answer"}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/library/refresh') then
  begin
    WebQueue.RequestLibraryRefresh;
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"ok":true}');
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/library/refresh') then
  begin
    if WebQueue.TakeRefreshResult(Added, FreshIds) then
    begin
      Answer := '';
      for Fresh := 0 to High(FreshIds) do
      begin
        if (Fresh > 0) then
          Answer := Answer + ',';
        Answer := Answer + IntToStr(FreshIds[Fresh]);
      end;
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"done":true,"added":' + IntToStr(Added) +
                   ',"ids":[' + Answer + ']}')
    end
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"done":false}');
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/roster') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', RosterToJson);
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/roster/photo') then
  begin
    SendPhoto(Sock, ParamToID(Query, 'id'));
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/roster/add') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"id":' + IntToStr(WebQueue.AddRosterEntry(GetParam(Body, 'name'),
                                                  GetParam(Body, 'photo'))) + '}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/roster/update') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.UpdateRosterEntry(ParamToID(Body, 'id'),
                                                   GetParam(Body, 'name'),
                                                   GetParam(Body, 'photo')),
                        'true', 'false') + '}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/roster/delete') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.DeleteRosterEntry(ParamToID(Body, 'id')),
                        'true', 'false') + '}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/roster/assign') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.AssignRoster(ParamToInt(Body, 'p', -1),
                                              ParamToID(Body, 'id')),
                        'true', 'false') + '}');
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/players') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', PlayersToJson);
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/players') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.SetPlayerName(ParamToInt(Body, 'p', -1),
                                               GetParam(Body, 'name')),
                        'true', 'false') + '}');
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/songs') then
  begin
    Offset := ParamToInt(Query, 'offset', 0);
    Limit  := ParamToInt(Query, 'limit', 60);
    if (Limit > 500) then
      Limit := 500;

    Songs := WebQueue.SearchSongs(GetParam(Query, 'q'), Offset, Limit,
                                  GetParam(Query, 'sort'),
                                  GetParam(Query, 'dir') = 'desc',
                                  ParamToID(Query, 'seed'), Total);
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                 SongsToJson(Songs, Total, Offset));
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/queue') then
  begin
    // the page polls this every few seconds per phone, so answer the common
    // "nothing changed since rev N" case without building the whole list
    if (GetParam(Query, 'rev') <> '') and (ParamToID(Query, 'rev') = WebQueue.Revision) then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"rev":' + IntToStr(WebQueue.Revision) + ',"unchanged":true}')
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', QueueToJson);
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/cover') then
  begin
    SendCover(Sock, ParamToID(Query, 'id'));
    Exit;
  end;

  if (Method = 'GET') and (Target = '/api/status') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"songs":' + IntToStr(WebQueue.SongCount) +
      ',"ready":' + IfThen(WebQueue.IndexReady, 'true', 'false') +
      ',"queue":' + IntToStr(WebQueue.Count) +
      ',"rev":' + IntToStr(WebQueue.Revision) + '}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/queue/add') then
  begin
    if WebQueue.Enqueue(ParamToID(Body, 'id'),
                        GetParam(Body, 'singer'),
                        GetParam(Body, 'short') = '1') then
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"ok":true}')
    else
      SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
                   '{"ok":false,"error":"Song is not available or the queue is full"}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/queue/remove') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.RemoveEntry(ParamToID(Body, 'entry')),
                        'true', 'false') + '}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/queue/shuffle') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.Shuffle, 'true', 'false') + '}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/wish') then
  begin
    WebQueue.AddWish(GetParam(Body, 'wish'), GetParam(Body, 'singer'));
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8', '{"ok":true}');
    Exit;
  end;

  if (Method = 'POST') and (Target = '/api/queue/move') then
  begin
    SendResponse(Sock, '200 OK', 'application/json; charset=utf-8',
      '{"ok":' + IfThen(WebQueue.MoveEntry(ParamToID(Body, 'entry'),
                                           StrToIntDef(GetParam(Body, 'offset'), 0)),
                        'true', 'false') + '}');
    Exit;
  end;

  SendResponse(Sock, '404 Not Found', 'text/plain; charset=utf-8', 'not found');
end;

{ TWebServer }

constructor TWebServer.Create;
begin
  inherited Create;

  fThread    := nil;
  fPort      := 0;
  fAddress   := '';
  fLastError := 'not started';
end;

destructor TWebServer.Destroy;
begin
  Stop;

  inherited;
end;

function TWebServer.Running: boolean;
begin
  Result := Assigned(fThread) and (fThread.StartError = '');
end;

function TWebServer.Start(APort: integer): boolean;
var
  Waited: integer;
begin
  Result := false;

  if Assigned(fThread) then
    Exit;

  if (APort <= 0) or (APort > 65535) then
  begin
    fLastError := Format('invalid port %d', [APort]);
    Log.LogError('Web queue server not started: ' + fLastError, 'UWebServer');
    Exit;
  end;

  // A phone that walks out of wifi mid response makes send() raise SIGPIPE,
  // which kills the whole game (this is what crashed it on 2026-10-10). The
  // per socket option below is kept as well, but this covers every send.
  {$IFDEF UNIX}
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
  {$ENDIF}

  // build the page once instead of lazily from whichever request gets there first
  if (CachedPage = '') then
    CachedPage := BuildWebQueuePage;
  if (CachedPlayersPage = '') then
    CachedPlayersPage := BuildWebPlayersPage;
  if (CachedBrokenPage = '') then
    CachedBrokenPage := BuildWebBrokenPage;
  if (CachedVideoPage = '') then
    CachedVideoPage := BuildWebVideoPage;
  if (CachedWishesPage = '') then
    CachedWishesPage := BuildWebWishesPage;

  fPort := APort;
  fThread := TWebServerThread.Create(APort);

  // wait for the socket to be bound so we can report failures right away
  Waited := 0;
  while (not fThread.Started) and (Waited < 2000) do
  begin
    Sleep(10);
    Inc(Waited, 10);
  end;

  if (fThread.StartError <> '') then
  begin
    fLastError := fThread.StartError;
    Log.LogError('Web queue server could not start: ' + fLastError, 'UWebServer');
    Stop;
    Exit;
  end;

  fLastError := '';
  fPort := fThread.Port;
  fAddress := BuildDisplayAddress(fPort);
  Log.LogStatus(Format('Web queue server listening on port %d, address shown in-game: %s',
                       [fPort, fAddress]), 'UWebServer');

  Result := true;
end;

procedure TWebServer.Stop;
var
  Sock: longint;
  Addr: TInetSockAddr;
begin
  if not Assigned(fThread) then
    Exit;

  fThread.Terminate;

  // the thread is blocked in accept(), a connection from here wakes it up
  Sock := fpSocket(AF_INET, SOCK_STREAM, 0);
  if (Sock >= 0) then
  begin
    FillChar(Addr, SizeOf(Addr), 0);
    Addr.sin_family := AF_INET;
    Addr.sin_port   := htons(word(fPort));
    Addr.sin_addr   := StrToNetAddr('127.0.0.1');

    fpConnect(Sock, @Addr, SizeOf(Addr));
    CloseSocket(Sock);
  end;

  fThread.WaitFor;
  FreeAndNil(fThread);

  fAddress := '';
end;

initialization
  InitCriticalSection(ThumbLock);

finalization
  DoneCriticalSection(ThumbLock);

end.

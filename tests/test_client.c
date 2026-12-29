// SPDX-License-Identifier: GPL-2.0-or-later
//
// Connects to the app with libvncclient, the library that Veyon Master uses,
// and compares the picture it receives with the test picture of the app.
//
//   test_client <port> <private key> <encodings> <file that makes the picture small>

#include <rfb/rfbclient.h>
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const char *keyFile;
static int updates, resizes, infos;

static uint32_t readSize(rfbClient *client)
{
    uint32_t size = 0;
    return ReadFromRFBServer(client, (char *)&size, 4) ? ntohl(size) : 0xffffffff;
}

static rfbBool sendMessage(rfbClient *client, const uint8_t *data, uint32_t length)
{
    uint32_t size = htonl(length);
    return WriteToRFBServer(client, (char *)&size, 4) && WriteToRFBServer(client, (const char *)data, length);
}

// the steps of handleSecTypeVeyon() in Veyon's core/src/VeyonConnection.cpp
static rfbBool authenticate(rfbClient *client, uint32_t scheme)
{
    char buffer[4096], command[1024];
    uint32_t size = readSize(client);
    if (scheme != 40 || size > sizeof(buffer) || !ReadFromRFBServer(client, buffer, size)) return FALSE;

    // method 3 (key file) as int, user name "t" as string
    static const uint8_t choice[] = {0, 0, 0, 2, 0, 0, 0, 0, 3, 0, 0, 0, 10, 0, 0, 0, 0, 2, 0, 't'};
    if (!sendMessage(client, choice, sizeof(choice)) || readSize(client) != 0) return FALSE;

    size = readSize(client);  // challenge: type, null flag, length, 128 bytes
    if (size != 137 || !ReadFromRFBServer(client, buffer, size)) return FALSE;
    FILE *file = fopen("build/challenge", "wb");
    fwrite(buffer + 9, 1, 128, file);
    fclose(file);
    snprintf(command, sizeof(command), "openssl dgst -sha512 -sign '%s' build/challenge", keyFile);
    file = popen(command, "r");
    uint8_t answer[2048] = {0, 0, 0, 10, 0, 0, 0, 0, 2, 0, 't', 0, 0, 0, 12, 0};
    uint32_t length = (uint32_t)fread(answer + 20, 1, 1024, file);
    pclose(file);
    uint32_t big = htonl(length);
    memcpy(answer + 16, &big, 4);
    return sendMessage(client, answer, 20 + length);
}

static rfbBool handleMessage(rfbClient *client, rfbServerToClientMsg *message)
{
    if (message->type != 41) return FALSE;
    uint32_t size = readSize(client);
    char *data = size < 1 << 20 ? malloc(size + 1) : NULL;
    rfbBool good = data && ReadFromRFBServer(client, data, size);
    free(data);
    infos++;
    return good;
}

static rfbBool resize(rfbClient *client)
{
    resizes++;
    free(client->frameBuffer);
    client->frameBuffer = calloc((size_t)client->width * client->height, 4);
    return client->frameBuffer != NULL;
}

static void updated(rfbClient *client) { updates++; }

static int matches(rfbClient *client)
{
    const uint32_t *p = (const uint32_t *)client->frameBuffer;
    int w = client->width, h = client->height;
    for (int step = 0; step < 4; step++) {
        int wrong = 0;
        for (int y = 0; y < h && !wrong; y++)
            for (int x = 0; x < w && !wrong; x++) {
                uint32_t want = x < 128 ? 0x336699 : (uint32_t)((x * 3 & 255) << 16 | y << 8 | (x ^ y));
                if (y >= 70 && y < 90 && x >= step * 64 && x < step * 64 + 20) want = 0xff0000;
                wrong = (p[y * w + x] & 0xffffff) != want;
            }
        if (!wrong) return 1;
    }
    return 0;
}

static int receive(rfbClient *client, int count)
{
    int target = updates + count;
    for (int i = 0; i < 200 && updates < target; i++) {
        int ready = WaitForMessage(client, 100000);
        if (ready < 0 || (ready > 0 && !HandleRFBServerMessage(client))) return 0;
    }
    return updates >= target;
}

int main(int argc, char *argv[])
{
    static uint32_t types[] = {40, 0};
    static rfbClientProtocolExtension extension;
    if (argc < 5) return 2;
    keyFile = argv[2];
    extension.securityTypes = types;
    extension.handleAuthentication = authenticate;
    extension.handleMessage = handleMessage;
    rfbClientRegisterExtension(&extension);

    rfbClient *client = rfbGetClient(8, 3, 4);
    client->format.redShift = 16;
    client->format.greenShift = 8;
    client->format.blueShift = 0;
    client->MallocFrameBuffer = resize;
    client->FinishedFrameBufferUpdate = updated;
    client->canHandleNewFBSize = TRUE;
    client->appData.encodingsString = argv[3];
    client->appData.useRemoteCursor = TRUE;
    client->serverHost = strdup("127.0.0.1");
    client->serverPort = atoi(argv[1]);
    unlink(argv[4]);
    if (!rfbInitClient(client, NULL, NULL)) { printf("cannot connect\n"); return 1; }

    if (!receive(client, 1) || client->width != 330 || !matches(client)) { printf("wrong first picture\n"); return 1; }
    for (int i = 0; i < 4; i++)
        if (!receive(client, 1) || !matches(client)) { printf("wrong picture %d\n", i); return 1; }

    // the user of the Mac changes the screen size, and changes it back
    fclose(fopen(argv[4], "w"));
    if (!receive(client, 3) || client->width != 220 || client->height != 120 || !matches(client)) {
        printf("wrong small picture %d x %d\n", client->width, client->height);
        return 1;
    }
    unlink(argv[4]);
    if (!receive(client, 3) || client->width != 330 || !matches(client)) { printf("wrong last picture\n"); return 1; }
    printf("libvncclient: %d updates, %d sizes, %d messages, all correct (%s)\n", updates, resizes, infos, argv[3]);
    rfbClientCleanup(client);
    return 0;
}

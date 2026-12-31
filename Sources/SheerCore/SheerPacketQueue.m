#import "SheerInternal.h"

void SheerQueueInit(SheerPacketQueue *q) {
    memset(q, 0, sizeof(*q));
    pthread_mutex_init(&q->mu, NULL);
    pthread_cond_init(&q->cv, NULL);
}

void SheerQueueFlush(SheerPacketQueue *q) {
    pthread_mutex_lock(&q->mu);
    SheerPacketNode *n = q->first;
    while (n) {
        SheerPacketNode *next = n->next;
        if (n->pkt) av_packet_free(&n->pkt);
        free(n);
        n = next;
    }
    q->first = q->last = NULL;
    q->count = 0;
    q->bytes = 0;
    q->duration = 0;
    pthread_mutex_unlock(&q->mu);
}

void SheerQueueDestroy(SheerPacketQueue *q) {
    SheerQueueFlush(q);
    pthread_mutex_destroy(&q->mu);
    pthread_cond_destroy(&q->cv);
}

void SheerQueueAbort(SheerPacketQueue *q) {
    pthread_mutex_lock(&q->mu);
    q->aborted = true;
    pthread_cond_broadcast(&q->cv);
    pthread_mutex_unlock(&q->mu);
}

void SheerQueueRestart(SheerPacketQueue *q) {
    pthread_mutex_lock(&q->mu);
    q->aborted = false;
    pthread_mutex_unlock(&q->mu);
}

void SheerQueuePut(SheerPacketQueue *q, AVPacket *pkt, int serial) {
    SheerPacketNode *n = calloc(1, sizeof(*n));
    n->pkt = pkt;
    n->serial = serial;
    pthread_mutex_lock(&q->mu);
    if (q->last) q->last->next = n; else q->first = n;
    q->last = n;
    q->count++;
    if (pkt) {
        q->bytes += pkt->size + (int64_t)sizeof(*n);
        q->duration += pkt->duration;
    }
    pthread_cond_signal(&q->cv);
    pthread_mutex_unlock(&q->mu);
}

int SheerQueueGet(SheerPacketQueue *q, AVPacket **outPkt, int *outSerial) {
    int ret;
    pthread_mutex_lock(&q->mu);
    for (;;) {
        if (q->aborted) { ret = -1; break; }
        SheerPacketNode *n = q->first;
        if (n) {
            q->first = n->next;
            if (!q->first) q->last = NULL;
            q->count--;
            if (n->pkt) {
                q->bytes -= n->pkt->size + (int64_t)sizeof(*n);
                q->duration -= n->pkt->duration;
            }
            *outPkt = n->pkt;
            *outSerial = n->serial;
            ret = n->pkt ? 1 : 2;
            free(n);
            break;
        }
        pthread_cond_wait(&q->cv, &q->mu);
    }
    pthread_mutex_unlock(&q->mu);
    return ret;
}

NSError *SheerError(int averror, NSString *what) {
    char buf[256] = {0};
    av_strerror(averror, buf, sizeof(buf));
    NSString *msg = [NSString stringWithFormat:@"%@: %s", what, buf];
    return [NSError errorWithDomain:@"Sheer" code:averror userInfo:@{NSLocalizedDescriptionKey: msg}];
}

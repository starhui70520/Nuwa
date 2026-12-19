  // Added only by stage-studio.mjs --sample-import. The active 300k catalog
  // and its 270k local bindings stay resident, read-only, for all shapes.
  private async runStudioImports(mode: string): Promise<void> {
    const shape = mode.slice('studio-import-'.length);
    this.scaleCheck(['local', 'single', 'twins', 'many'].includes(shape), 'import mode');
    for (const count of [100, 1000, 3000, 30000, 100000, 270000]) {
      await this.scalePause(240);
      await this.verifyStudioImport(shape, count);
    }
    this.scaleCheck(this.studioSnapshot.bindings.length === 270000 && this.history.sessions.length === 300000 &&
      this.projectSessions('p0').length === 135000, 'unchanged studio');
  }

  private async verifyStudioImport(shape: string, count: number): Promise<void> {
    const source = this.studioSnapshot.bindings;
    const branches: NativeConversationSummary[] = [];
    const incoming: SessionCreationBinding[] = [];
    for (let i = 0; i < count; i++) {
      const link = source[i];
      if (link.sessionId !== 'd-' + i || link.sourceSessionId !== undefined) throw new Error('unexpected source');
      if (shape === 'local') incoming.push(link);
      else {
        const origin = shape === 'single' ? 'a' + i : shape === 'twins' ? 'a' + (i >> 1) : 'shared';
        incoming.push({ sessionId: origin, sourceSessionId: origin, sessionCreatedAt: i, mode: link.mode,
          groupId: link.groupId, characterId: link.characterId, createdAt: link.createdAt });
        branches.push({ id: link.sessionId, title: '', archiveSessionId: origin, createdAt: i, updatedAt: i });
      }
      if (i % 4096 === 4095) await this.scalePause(1);
    }
    const payload: StudioPackagePayload = {
      sourceFormat: 'fixture', groups: [], characters: [], worldbook: [], bindings: incoming,
    };
    const sessions: NativeConversationSummary[] = shape === 'local' ? this.history.sessions : branches;
    let current = createEmptyStudioSnapshot();
    const phases = shape === 'local' ? ['first', 'replay', 'collision'] : ['first', 'replay'];
    for (const phase of phases) {
      if (phase === 'collision') current = this.studioSnapshot;
      await this.scalePause(160);
      const started = Date.now();
      const next = importStudioPayloadIntoSnapshot(current, payload, undefined, sessions);
      const elapsed = Date.now() - started;
      const rows = next.bindings;
      const previous = current.bindings;
      traceStudio('studio import=' + shape + ' count=' + count + ' phase=' + phase + ' ms=' + elapsed +
        ' heapUsedKiB=' + scaleDebug.getAppVMMemoryInfo().heapUsed +
        ' heapLimitKiB=' + scaleDebug.getAppMemoryLimit().vmHeapLimit);
      await this.scalePause(40);
      this.scaleCheck(rows.length === (phase === 'collision' ? 270000 : count), 'import size');
      for (let i = 0; i < rows.length; i++) {
        const row = rows[i];
        const original = source[i];
        if (row.sessionId !== original.sessionId || row.mode !== original.mode ||
          row.groupId !== original.groupId || row.characterId !== original.characterId ||
          row.createdAt !== original.createdAt || original.sourceSessionId !== undefined ||
          (phase !== 'first' && row !== previous[i])) throw new Error('wrong membership ' + phase + ' ' + i);
        if (phase !== 'collision' && (row.sourceSessionId !== incoming[i].sessionId ||
          row.sessionCreatedAt !== incoming[i].sessionCreatedAt)) throw new Error('wrong source ' + i);
        if (i % 4096 === 4095) await this.scalePause(1);
      }
      current = next;
    }
    traceStudio('studio imported=' + shape + ' count=' + count + ' phases=' + phases.length + ' verified=true');
  }

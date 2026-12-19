  // Included only in the isolated scale HAP by stage-interaction.mjs.
  private scaleInputAt: number = 0;
  private scaleFirstRows: boolean = false;
  private scaleFirstFrame: boolean = false;
  private scaleFrameCount: number = 0;
  private scaleFrameMs: number = 0;
  private scaleQuery: string = '';
  private scaleLastBlink: string = '';

  private scaleInput(query: string): void {
    this.scaleInputAt = Date.now();
    this.scaleFirstRows = false;
    this.scaleFirstFrame = false;
    this.scaleQuery = ['j', 'ju', 'jum', 'jump', 'bodypin', 'titlepin', 'notfound', '青', '青石', '青石街'].includes(query) ? query : 'other';
    this.scaleMark('input');
  }

  private scaleMark(stage: string): void {
    if (stage === 'blink') this.scaleLastBlink = this.blinkingJumpMessageId;
    if (this.scaleInputAt <= 0) return;
    scaleTrace('ui phase=' + stage + ' q=' + this.scaleQuery + ' since=' + (Date.now() - this.scaleInputAt) +
      ' count=' + this.sidebarResultCount + ' frames=' + this.scaleFrameCount + ' wait=' + this.scaleFrameMs +
      ' pending=' + this.sidebarSearching);
  }

  private scalePublished(): void {
    if (this.scaleInputAt <= 0 || !this.sidebarResultCount || !this.sidebarQuery || this.scaleFirstRows) return;
    this.scaleFirstRows = true;
    this.scaleMark('rows');
    const start = this.scaleInputAt;
    const generation = this.searchQueryGen;
    this.getUIContext().postFrameCallback(new AfterRenderCallback((): void => {
      if (this.scaleInputAt !== start || this.searchQueryGen !== generation || !this.sidebarResultCount ||
        !this.visible || this.sidebarSearchSuspended) return;
      this.scaleFirstFrame = true;
      this.scaleMark('render');
    }));
  }

  private beginScaleDriver(): void {
    const size = AppStorage.get<number>('nuwa_interaction') ?? 0;
    if (!size || this.host().abilityInfo.bundleName !== 'com.rankchord.nuwascale') return;
    const mode = AppStorage.get<string>('nuwa_interaction_mode');
    const driver = mode === 'switch' ? this.runSwitchDriver(size) :
      mode === 'typing' ? this.runTypingDriver(size) : this.runScaleDriver(size);
    void driver.catch((e: Error): void => {
      scaleTrace('failed interaction=' + e.message);
    });
  }

  private scalePause(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => { setTimeout(resolve, ms); });
  }

  private async scaleWait(name: string, ready: () => boolean): Promise<void> {
    const start = Date.now();
    while (!ready()) {
      if (Date.now() - start >= 90000) throw new Error('timeout ' + name);
      await this.scalePause(24);
    }
  }

  private scaleCheck(valid: boolean, name: string): void {
    if (!valid || this.historySaveError || this.sidebarSearchIncomplete) throw new Error('invalid ' + name);
  }

  private scaleRows(): NativeSidebarSession[] {
    const rows: NativeSidebarSession[] = [];
    for (const row of this.sidebarRows) {
      if (row.session) rows.push(row.session);
    }
    return rows;
  }

  private scaleAssertRows(size: number, expected: number): void {
    const rows = this.scaleRows();
    this.scaleCheck(rows.length === expected, 'page length');
    for (let i = 0; i < rows.length; i++) {
      const id = 'd-' + (size - i - 1);
      const hit = rows[i].searchHit;
      this.scaleCheck(rows[i].id === id && hit?.messageId === id + '-a' && !!hit?.snippet &&
        !hit?.deferred && hit?.snippet.includes('Jump' + (size - i - 1) + 'x') === true, 'page order ' + i);
    }
  }

  private async scaleSelect(id: string, early: boolean, earlyQuery: string = 'jump'): Promise<void> {
    const first = this.scaleRows()[0];
    this.scaleCheck(first.id === id && first.searchHit?.messageId === id + '-a' &&
      this.sidebarSearching === early && this.drawerOpen, 'selection');
    const gen = this.searchQueryGen;
    this.scaleLastBlink = '';
    const now = Date.now();
    const target = first.searchHit && !first.searchHit.isTitleHit ? (first.searchHit.messageId ?? '') : '';
    this.activate(first.id, target);
    await this.scaleWait('jump', (): boolean => this.scaleLastBlink === target);
    this.scaleCheck(this.history.activeId === id && !this.drawerOpen && this.pendingJumpMessageId === '' &&
      this.messagePath.length === 2 && this.messagePath[1].id === target, 'jump target');
    scaleTrace('selected early=' + early + ' id=' + id + ' ms=' + (Date.now() - now));
    await this.scaleWait('checkpoint', (): boolean => !this.sidebarPreparing && this.historyWritesPending === 0);
    this.scaleCheck(!this.hasPendingHistorySave() && !this.sidebarSearching && this.sidebarSearchSuspended &&
      this.searchQueryGen > gen && this.sidebarQuery === (early ? earlyQuery : 'bodypin'), 'hidden search suspended');
    if (!early) this.changeSidebarQuery('');
  }

  private scaleSwitchAt: number = 0;
  private scaleSwitchSaves: number[] = [];
  private scaleFallbacks: number = 0;

  private scaleSaveComplete(): void {
    if (this.scaleSwitchAt && this.scaleSwitchSaves.length < 2) this.scaleSwitchSaves.push(Date.now());
  }

  private async runSwitchDriver(size: number): Promise<void> {
    await this.scaleWait('home', (): boolean => this.loaded && this.visible && !this.sidebarPreparing);
    this.scaleCheck(this.history.sessions.length === size && this.history.activeId === null, 'switch fixture');
    this.setDrawer(true);
    await this.scalePause(350);
    this.changeSidebarQuery('jump');
    await this.scaleWait('two targets', (): boolean => this.scaleFirstFrame && this.sidebarResultCount >= 2);
    const rows = this.scaleRows();
    this.scaleAssertRows(size, rows.length);
    this.scaleCheck(this.sidebarSearching && this.drawerOpen, 'switch before query completes');
    const first = rows[0].id;
    const second = rows[1].id;
    this.scaleSwitchAt = Date.now();
    this.activate(first, first + '-a');
    await this.scaleWait('first target', (): boolean => this.scaleLastBlink === first + '-a');
    const firstBlink = Date.now();
    this.scaleCheck(this.history.activeId === first && this.messagePath[1]?.id === first + '-a' &&
      this.historyWritesPending > 0 && this.canModifyHistory(), 'first target during checkpoint');
    // Use the two IDs captured from the same visible prefix. This is an application
    // controller stress test, without the delay of another physical drawer gesture.
    const requested = Date.now();
    this.activate(second, second + '-a');
    const accepted = Date.now();
    this.scaleCheck(this.history.activeId === second && this.historyWritesPending >= 2, 'overlapping selections');
    await this.scaleWait('second target', (): boolean => this.scaleLastBlink === second + '-a');
    const secondBlink = Date.now();
    this.scaleCheck(this.history.activeId === second && this.messagePath[1]?.id === second + '-a', 'second target');
    await this.scaleWait('both selections', (): boolean => this.historyWritesPending === 0 && !this.sidebarPreparing);
    this.scaleCheck(!this.hasPendingHistorySave() && this.scaleSwitchSaves.length === 2 &&
      this.scaleSwitchSaves[0] >= requested && this.scaleSwitchSaves[1] >= this.scaleSwitchSaves[0] &&
      this.scaleFallbacks === 0, 'selection checkpoints');
    scaleTrace('verified switches=2 first=' + first + ' second=' + second + ' firstBlink=' +
      (firstBlink - this.scaleSwitchAt) + ' nextRequested=' + (requested - this.scaleSwitchAt) +
      ' nextAccepted=' + (accepted - this.scaleSwitchAt) + ' firstSaved=' +
      (this.scaleSwitchSaves[0] - this.scaleSwitchAt) + ' nextBlink=' + (secondBlink - this.scaleSwitchAt) +
      ' nextSaved=' + (this.scaleSwitchSaves[1] - this.scaleSwitchAt) + ' fallback=' + this.scaleFallbacks);
    this.scaleSwitchAt = 0;
    this.setDrawer(true);
    this.changeSidebarQuery('bodypin');
    await this.scaleWait('last body', (): boolean => !this.sidebarSearching && this.scaleFirstFrame);
    this.scaleCheck(this.sidebarResultCount === 1 && this.sidebarSearchHits.size === 1, 'oldest body');
    await this.scaleSelect('d-0', false);
    scaleTrace('complete mode=switch sessions=' + size + ' messages=' + size * 2 + ' checks=passed');
  }

  private async verifyTypingQuery(size: number, query: string): Promise<void> {
    this.changeSidebarQuery(query);
    await this.scaleWait('typing preview', (): boolean => this.scaleFirstFrame && this.sidebarResultCount > 0);
    const preview = this.scaleRows().length;
    this.scaleCheck(this.sidebarSearching && preview > 0 && preview <= 60, 'typing first frame');
    this.scaleAssertRows(size, preview);
    await this.scaleWait('typing complete', (): boolean => !this.sidebarSearching);
    this.scaleCheck(this.sidebarResultCount === size && this.sidebarSearchHits.size === size, 'typing total');
    this.scaleAssertRows(size, 60);
    this.maybeLoadSidebarPage(this.sidebarRows.length - 1);
    await this.scaleWait('typing next page', (): boolean => this.scaleRows().length === 120 &&
      this.scaleRows().every((s: NativeSidebarSession): boolean => !!s.searchHit?.snippet && !s.searchHit?.deferred));
    this.scaleAssertRows(size, 120);
    this.scaleCheck(this.scaleRows().every((row: NativeSidebarSession): boolean => {
      const hit = row.searchHit;
      return !!hit && hit.snippet.slice(hit.highlightStart, hit.highlightEnd) === query;
    }), 'typing highlight');
    let rowNo = 0;
    let tick = Date.now();
    for (const group of this.filteredSidebarGroups) {
      for (const session of group.sessions) {
        const id = 'd-' + (size - ++rowNo);
        if (session.id !== id || this.sidebarSearchHits.get(id)?.messageId !== id + '-a') {
          throw new Error('incorrect typing result at index ' + rowNo);
        }
        if (rowNo % 512 === 0 && Date.now() - tick >= 10) {
          await this.scalePause(6);
          tick = Date.now();
        }
      }
    }
    this.scaleCheck(rowNo === size && this.sidebarQuery === query, 'typing order');
    scaleTrace('verified chars=' + query.length + ' preview=' + preview + ' ordered=' + rowNo + ' highlighted=120');
    this.changeSidebarQuery('');
    await this.scalePause(150);
  }

  private async runTypingDriver(size: number): Promise<void> {
    await this.scaleWait('home', (): boolean => this.loaded && this.visible && !this.sidebarPreparing);
    this.scaleCheck(this.history.sessions.length === size && this.history.activeId === null &&
      this.scaleRows()[0]?.id === 'd-' + (size - 1), 'typing fixture');
    this.setDrawer(true);
    await this.scalePause(350);
    for (const query of ['青', '青石', '青石街']) await this.verifyTypingQuery(size, query);
    this.changeSidebarQuery('青');
    await this.scaleWait('typing cancel', (): boolean => this.scaleFirstFrame && this.sidebarResultCount > 0);
    await this.scalePause(220);
    this.scaleCheck(this.sidebarSearching, 'typing cancellation in progress');
    const previous = this.searchQueryGen;
    this.changeSidebarQuery('青石');
    await this.scalePause(25);
    this.changeSidebarQuery('青石街');
    await this.scaleWait('typing open', (): boolean => this.scaleFirstFrame && this.sidebarResultCount > 0);
    this.scaleCheck(this.searchQueryGen > previous && this.sidebarQuery === '青石街' &&
      this.scaleRows().every((row: NativeSidebarSession): boolean => {
        const hit = row.searchHit;
        return !!hit && hit.snippet.slice(hit.highlightStart, hit.highlightEnd) === '青石街';
      }), 'typing stale replacement');
    scaleTrace('verified cancellation=true final=青石街');
    await this.scaleSelect('d-' + (size - 1), true, '青石街');
    this.setDrawer(true);
    await this.scaleWait('resume', (): boolean => this.sidebarSearching && !this.sidebarSearchSuspended &&
      this.sidebarQuery === '青石街' && this.scaleRows()[0]?.searchHit?.messageId === 'd-' + (size - 1) + '-a');
    scaleTrace('verified resume=true id=d-' + (size - 1));
    this.changeSidebarQuery('bodypin');
    await this.scaleWait('oldest body', (): boolean => !this.sidebarSearching && this.scaleFirstFrame);
    this.scaleCheck(this.sidebarResultCount === 1 && this.sidebarSearchHits.size === 1, 'oldest body');
    await this.scaleSelect('d-0', false);
    scaleTrace('complete mode=typing sessions=' + size + ' messages=' + size * 2 + ' checks=passed');
  }

  private async runScaleDriver(size: number): Promise<void> {
    await this.scaleWait('home', (): boolean => this.loaded && this.visible && !this.sidebarPreparing);
    this.scaleCheck(this.history.sessions.length === size && this.history.activeId === null &&
      this.scaleRows()[0]?.id === 'd-' + (size - 1), 'fixture');
    this.setDrawer(true);
    await this.scalePause(350);
    this.changeSidebarQuery('jump');
    await this.scaleWait('preview', (): boolean => this.scaleFirstFrame && this.sidebarResultCount > 0);
    const preview = this.scaleRows().length;
    this.scaleCheck(this.sidebarSearching && preview > 0 && preview <= 60, 'early render');
    this.scaleAssertRows(size, preview);
    await this.scaleWait('complete', (): boolean => !this.sidebarSearching);
    this.scaleCheck(this.sidebarResultCount === size && this.sidebarSearchHits.size === size, 'all hits');
    this.scaleAssertRows(size, 60);
    this.maybeLoadSidebarPage(this.sidebarRows.length - 1);
    await this.scaleWait('second page', (): boolean => this.scaleRows().length === 120 &&
      this.scaleRows().every((s: NativeSidebarSession): boolean => !!s.searchHit?.snippet && !s.searchHit?.deferred));
    this.scaleAssertRows(size, 120);
    scaleTrace('verified preview=' + preview + ' ordered=120 total=' + size);
    this.changeSidebarQuery('');
    await this.scalePause(150);
    this.changeSidebarQuery('jump');
    await this.scaleWait('cancel preview', (): boolean => this.scaleFirstFrame && this.sidebarResultCount > 0);
    await this.scalePause(250);
    this.scaleCheck(this.sidebarSearching, 'long query awaiting cancellation');
    const cancelled = this.searchQueryGen;
    this.changeSidebarQuery('notfound');
    await this.scalePause(25);
    this.changeSidebarQuery('bodypin');
    await this.scalePause(25);
    this.changeSidebarQuery('titlepin');
    await this.scaleWait('replacement title', (): boolean => !this.sidebarSearching && this.scaleFirstFrame);
    await this.scalePause(450);
    this.scaleCheck(this.searchQueryGen > cancelled && this.sidebarQuery === 'titlepin' &&
      this.sidebarResultCount === 1 && this.scaleRows()[0]?.id === 'd-0' && this.sidebarSearchHits.size === 1 &&
      this.scaleRows()[0].searchHit?.isTitleHit === true, 'stale result');
    scaleTrace('verified cancellation=true final=titlepin');
    this.changeSidebarQuery('j');
    await this.scalePause(25);
    this.changeSidebarQuery('ju');
    await this.scalePause(25);
    this.changeSidebarQuery('jum');
    await this.scalePause(25);
    this.changeSidebarQuery('jump');
    await this.scaleWait('open preview', (): boolean => this.scaleFirstFrame && this.sidebarResultCount > 0);
    await this.scaleSelect('d-' + (size - 1), true);
    this.setDrawer(true);
    await this.scaleWait('resume', (): boolean => this.sidebarSearching && !this.sidebarSearchSuspended &&
      this.sidebarQuery === 'jump' && this.scaleRows()[0]?.searchHit?.messageId === 'd-' + (size - 1) + '-a');
    scaleTrace('verified resume=true id=d-' + (size - 1));
    this.changeSidebarQuery('bodypin');
    await this.scaleWait('oldest body', (): boolean => !this.sidebarSearching && this.scaleFirstFrame);
    this.scaleCheck(this.sidebarResultCount === 1 && this.sidebarSearchHits.size === 1, 'oldest body');
    await this.scaleSelect('d-0', false);
    scaleTrace('complete mode=interaction sessions=' + size + ' messages=' + size * 2 + ' checks=passed');
  }

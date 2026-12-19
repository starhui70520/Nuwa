  // Included only in the isolated no-network studio benchmark.
  private async runStudioDriver(count: number): Promise<void> {
    await this.scaleWait('studio load', (): boolean => this.loaded && !this.sidebarPreparing);
    this.scaleCheck(!this.studioReadError && this.history.sessions.length === count && count === 300000, 'catalog');
    this.scaleCheck(this.studioSnapshot.bindings.length === 270000 && this.studioSnapshot.characters.length === 240 &&
      this.studioSnapshot.creationGroups.length === 180 && this.sidebarProjects.size === 180, 'studio');
    const sessions = this.sidebarSessions ?? [];
    this.scaleCheck(sessions.length === 30000 && this.sidebarProjectChats.length === 269760 &&
      this.projectSessions('p0').length === 135000, 'partition');
    const rank = new Uint32Array(count);
    for (let i = 0; i < count; i++) {
      const v = Number(this.history.sessions[i].id.slice(2));
      if (!Number.isInteger(v) || v < 0 || v >= count || rank[v]) throw new Error('unexpected catalog');
      rank[v] = i + 1;
      if (i % 4096 === 4095) await this.scalePause(1);
    }
    const seen = new Uint8Array(count);
    for (let g = 0; g < 180; g++) {
      const group = 'p' + g;
      const chapters = this.projectSessions(group);
      let previous = 0;
      for (let i = 0; i < chapters.length; i++) {
        const value = Number(chapters[i].id.slice(2));
        if (value < 0 || value >= 270000 || rank[value] <= previous || seen[value] || (value >= 135000 && value < 135240) ||
          studioFixtureProject(value) !== group) throw new Error('wrong chapter ' + value);
        seen[value] = 1;
        previous = rank[value];
        if (i % 4096 === 4095) await this.scalePause(1);
      }
      if (g % 8 === 7) await this.scalePause(1);
    }
    for (let i = 0; i < sessions.length; i++) {
      const v = Number(sessions[i].id.slice(2));
      if (v < 270000 || v >= count || seen[v]) throw new Error('wrong plain chat');
      seen[v] = 1;
    }
    for (let i = 0; i < count; i++) {
      const character = i >= 135000 && i < 135240;
      if (seen[i] !== (character ? 0 : 1)) throw new Error('omitted or duplicated membership');
      if (i % 8192 === 8191) await this.scalePause(1);
    }
    this.scaleCheck(this.bindingForSession('d-135000')?.characterId === 'c0' &&
      this.bindingForSession('d-135239')?.characterId === 'c239', 'character');
    let lookupMs = 0;
    for (let i = 0; i < 64; i++) {
      const before = Date.now();
      const link = this.bindingForSession(i % 2 ? 'd-299999' : 'd-269999');
      lookupMs += Date.now() - before;
      this.scaleCheck(i % 2 ? link === undefined : link?.groupId === studioFixtureProject(269999), 'binding');
      if (i % 4 === 3) await this.scalePause(1);
    }
    traceStudio('studio lookups=64 ms=' + lookupMs);
    for (let i = 0; i < 3; i++) {
      const start = Date.now();
      this.refreshSidebarHistory();
      traceStudio('studio repeated=' + i + ' ms=' + (Date.now() - start));
      await this.scaleWait('regroup', (): boolean => !this.sidebarPreparing);
    }
    this.scaleCheck(this.sidebarProjectChats.length === 269760 && this.projectSessions('p0').length === 135000,
      'membership changed after refresh');
    traceStudio('studio verified=300000 plain=30000 chapters=269760 characters=240 projects=180 major=135000');
    const search = AppStorage.get<string>('nuwa_interaction_mode') === 'studio-search';
    if (search) await this.verifyStudioSearch();
    traceStudio('complete mode=' + (search ? 'studio-search' : 'studio-read') +
      ' sessions=300000 messages=600000 links=270000 checks=passed');
  }

  private async verifyStudioSearch(): Promise<void> {
    this.setDrawer(true);
    await this.scalePause(360);
    // Cancel an early wide match and require that it cannot repopulate a later title query.
    this.changeSidebarQuery('jump');
    await this.scaleWait('wide early result', (): boolean => this.scaleFirstFrame && this.sidebarSearching);
    const titleStart = Date.now();
    this.changeSidebarQuery('titlepin');
    await this.scaleWait('project title', (): boolean => this.visibleSidebarProjects().length === 1 &&
      this.visibleProjectChapters('p0').length === 1);
    const firstTitle = Date.now() - titleStart;
    this.scaleCheck(this.visibleSidebarProjects()[0]?.id === 'p0' &&
      this.visibleProjectChapters('p0')[0]?.id === 'd-0' && this.sidebarResultCount === 0, 'title location');
    await this.scaleWait('project title final', (): boolean => !this.sidebarSearching);
    this.scaleCheck(this.visibleSidebarProjects().length === 1 && this.visibleProjectChapters('p0').length === 1 &&
      this.visibleProjectChapters('p0')[0]?.id === 'd-0' && this.sidebarResultCount === 0, 'final title location');
    traceStudio('studio title=d-0 firstMs=' + firstTitle + ' completeMs=' + (Date.now() - titleStart) + ' cancel=true');
    await this.scalePause(1200);
    const broadStart = Date.now();
    this.changeSidebarQuery('jump');
    await this.scaleWait('wide first page', (): boolean => this.scaleFirstFrame && this.sidebarSearching);
    const firstPlain = Date.now() - broadStart;
    this.scaleAssertRows(300000, this.scaleRows().length);
    await this.scaleWait('wide final', (): boolean => !this.sidebarSearching);
    this.scaleCheck(this.sidebarResultCount === 30000 && this.sidebarSearchHits.size === 299760 &&
      this.filteredSidebarProjects().length === 180 && this.visibleSidebarProjects().length === 24 &&
      this.projectResultsCollapsed, 'broad totals and stable preview');
    this.projectResultsCollapsed = false;
    await this.scalePause(350);
    let chapters = 0;
    const major = this.projectSessions('p0');
    const groups = this.filteredSidebarProjects();
    for (const group of groups) {
      const all = this.projectSessions(group.id);
      const matches = this.projectChapters(group.id);
      this.scaleCheck(matches.length === all.length, 'chapter count');
      for (let i = 0; i < matches.length; i++) {
        const id = matches[i].id;
        const hit = this.sidebarSearchHits.get(id);
        if (all[i].id !== id || hit?.messageId !== id + '-a') throw new Error('wrong project hit ' + id);
        if (++chapters % 4096 === 0) await this.scalePause(1);
      }
    }
    this.scaleCheck(chapters === 269760 && this.visibleProjectChapters('p0').length === 12 &&
      this.visibleProjectChapters('p0')[0]?.id === major[0].id, 'major chapter page one');
    this.shiftProjectWindow('p0', major.length, 12, 1);
    await this.scalePause(200);
    this.scaleCheck(this.visibleProjectChapters('p0')[0]?.id === major[12].id, 'major chapter page two');
    this.shiftProjectWindow('', groups.length, 24, 1);
    await this.scalePause(200);
    this.scaleCheck(this.visibleSidebarProjects()[0]?.id === groups[24].id, 'project page two');
    this.shiftProjectWindow('', groups.length, 24, -1);
    await this.scalePause(200);
    this.scaleCheck(this.visibleSidebarProjects()[0]?.id === groups[0].id &&
      this.visibleProjectChapters('p0')[0]?.id === major[12].id, 'independent page position');
    traceStudio('studio hits=299760 plain=30000 project=269760 pages=2 firstMs=' + firstPlain +
      ' verifiedMs=' + (Date.now() - broadStart));
    this.changeSidebarQuery('bodypin');
    await this.scaleWait('body chapter', (): boolean => !this.sidebarSearching);
    this.scaleCheck(!this.projectResultsCollapsed && this.sidebarResultCount === 0 && this.sidebarSearchHits.size === 1 &&
      this.visibleSidebarProjects().length === 1 && this.visibleSidebarProjects()[0].id === 'p0' &&
      this.visibleProjectChapters('p0').length === 1 && this.visibleProjectChapters('p0')[0].id === 'd-0' &&
      this.sidebarSearchHits.get('d-0')?.messageId === 'd-0-a', 'body hit');
    this.scaleLastBlink = '';
    const selected = Date.now();
    this.openProjectChapter('d-0');
    await this.scaleWait('project jump', (): boolean => this.scaleLastBlink === 'd-0-a');
    this.scaleCheck(!this.drawerOpen && this.history.activeId === 'd-0' && this.pendingJumpMessageId === '' &&
      this.messagePath.length === 2 && this.messagePath[1].id === 'd-0-a', 'project destination');
    await this.scaleWait('project checkpoint', (): boolean => !this.sidebarPreparing &&
      this.historyWritesPending === 0 && !this.hasPendingHistorySave());
    this.scaleCheck(!this.sidebarSearching && !this.drawerOpen && this.sidebarQuery === 'bodypin', 'hidden page');
    traceStudio('studio body=d-0-a jumpAndSaveMs=' + (Date.now() - selected));
    this.changeSidebarQuery('');
  }
